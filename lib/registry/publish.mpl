from DriftStagedSpecs import (
  StagedIndexSite,
  StagedLandingEvidence,
  StagedLandingRequest,
  StagedLandingResult,
  StagedSpecScope,
  read_landing,
  read_landing_in_transaction
)
from ParserCheck import PublishClickHouse, check_tests
from ParserDraft import ParserDraft, read_draft, rebind_callsite_draft
from ParserRuntime.Transform import ParserContext

# Bind this target from the caller's authenticated project and source decision.
pub struct PublishTarget do
  project_id :: Int
  template_id :: String
  event_type_id :: String
  origin :: String
  status :: String
  release_commit :: Option<String>
end

pub struct LandedPublishRequest do
  org_id :: String
  repository_id :: Int
  service_id :: String
  deletion_epoch :: Int
  commit_sha :: String
  extractor_version :: Int
  path :: String
  blob_sha :: String
  site_id :: U64
  skeleton_hash :: U64
  stage_id :: Int
  repo :: String
end

fn check_authority(conn :: borrow PgConn,
  target :: PublishTarget,
  draft :: ParserDraft,
  raw :: String,
  lock :: Bool) -> Option<Int>!String do
  let field_lock = if lock do
    "FOR SHARE OF r"
  else
    ""
  end
  let authority_lock = if lock do
    "FOR UPDATE OF t FOR SHARE OF e"
  else
    ""
  end
  let query = """
SELECT coalesce(l.published_snapshot_version::text, '') AS receipt
FROM public.registry_templates AS t
JOIN public.registry_event_types AS e ON e.project_id = t.project_id AND e.id = $3
LEFT JOIN public.registry_parser_specs AS p
  ON (p.project_id, p.template_id, p.event_type_id, p.version) = (t.project_id, t.id, e.id, $6::bigint)
  AND p.spec_source COLLATE "C" = $5::text
LEFT JOIN public.registry_live_versions AS l
  ON (l.project_id, l.template_id, l.parser_version) = (p.project_id, p.template_id, p.version)
WHERE t.project_id = $1::bigint AND t.id = $2 AND e.name = $4
  AND (t.event_type_id IS NULL OR t.event_type_id = e.id)
  AND t.status <> 'retired'
  AND (t.source - 'valid_from_commit') = (($5::jsonb -> 'source') - 'valid_from_commit')
  AND t.match_pattern = ($5::jsonb -> 'match')
  AND NOT EXISTS (
    SELECT 1
    FROM jsonb_array_elements($5::jsonb -> 'fields') AS f
    WHERE NOT EXISTS (
      SELECT 1 FROM public.registry_fields AS r
      WHERE r.project_id = t.project_id AND r.event_type_id = e.id AND r.id = f->>'id'
        AND r.field_type = f->>'type' AND r.unit IS NOT DISTINCT FROM f->>'unit'
        AND (l.published_snapshot_version IS NOT NULL OR r.pii_class = coalesce(f->>'pii', 'none'))
      #{field_lock}
    )
  )
#{authority_lock}
"""
  let rows = Pg.query(conn,
    query,
    [
      "#{target.project_id}",
      target.template_id,
      target.event_type_id,
      draft.event_name,
      raw,
      "#{draft.version}"
    ])?
  case rows do
    [row] ->
      let receipt = Map.get(row, "receipt")
      if receipt == "" do
        Ok(None)
      else
        let snapshot = Option.ok_or(String.to_int(receipt), "invalid registry snapshot receipt")?
        Ok(Some(snapshot))
      end
    _ -> Err("parser draft differs from the registered template, source, or event schema")
  end
end

fn lock_registry_publish(conn :: borrow PgConn, project :: Int) -> Unit!String do
  let _ = Pg.query(conn, "SELECT pg_advisory_xact_lock(4708387100000000 + $1::bigint)", ["#{project}"])?
  Ok(())
end

fn store_version(conn :: borrow PgConn,
  target :: PublishTarget,
  draft :: ParserDraft,
  raw :: String) -> Int!String do
  let project = "#{target.project_id}"
  let version = "#{draft.version}"
  case check_authority(conn, target, draft, raw, true)? do
    Some(receipt) -> return Ok(receipt)
    None -> ()
  end
  let prior = Pg.query(conn,
    """
    SELECT p.version::text AS version, (p.spec_source COLLATE "C" = $3)::text AS same_source
    FROM public.registry_parser_specs AS p
    WHERE p.project_id = $1::bigint AND p.template_id = $2
    ORDER BY (p.version = $4::bigint) DESC, p.version DESC LIMIT 1
    """,
    [project, target.template_id, raw, version])?
  for row in prior do
    let previous = Option.ok_or(String.to_int(Map.get(row, "version")),
      "invalid stored parser version")?
    if previous == draft.version && Map.get(row, "same_source") == "true" do
      return Err("parser version is no longer live")
    end
    if previous >= draft.version do
      return Err("parser version must advance")
    end
  end
  let updated = Pg.execute(conn,
    """
    UPDATE public.registry_templates
    SET event_type_id = $3, status = CASE WHEN status = 'active' THEN status ELSE $4 END
    WHERE project_id = $1::bigint AND id = $2
    """,
    [project, target.template_id, target.event_type_id, draft.status])?
  if updated != 1 do
    return Err("registry could not attach the template")
  end
  let inserted = Pg.execute(conn,
    """
    INSERT INTO public.registry_parser_specs (project_id, template_id, event_type_id, version, spec, spec_source, published_at)
    VALUES ($1::bigint, $2, $3, $4::bigint, $5::text::jsonb, $5::text, clock_timestamp())
    """,
    [project, target.template_id, target.event_type_id, version, raw])?
  if inserted != 1 do
    return Err("registry did not insert the parser version")
  end
  let snapshots = Pg.query(conn,
    """
    WITH live_specs AS (
      SELECT p.*
      FROM public.registry_parser_specs AS p
      WHERE p.project_id = $1::bigint AND (
        (p.template_id = $2 AND p.version = $3::bigint)
        OR EXISTS (
          SELECT 1 FROM public.registry_live_versions AS l
          WHERE (l.project_id, l.template_id, l.parser_version) = (p.project_id, p.template_id, p.version)
        )
      )
    ), parsers AS (
      SELECT p.template_id, p.version, coalesce(p.spec_source, p.spec::text) AS source,
        jsonb_build_object(
          'template_id', t.id, 'event_type_id', e.id, 'parser_version', p.version,
          'template_storage_id', t.storage_id::text, 'event_type_storage_id', e.storage_id::text,
          'fields', coalesce(fields.entries, '[]'::jsonb)
        ) AS storage,
        fields.complete
      FROM live_specs AS p
      JOIN public.registry_templates AS t
        ON (t.project_id, t.id, t.event_type_id) = (p.project_id, p.template_id, p.event_type_id)
      JOIN public.registry_event_types AS e
        ON (e.project_id, e.id) = (p.project_id, p.event_type_id)
      CROSS JOIN LATERAL (
        SELECT jsonb_agg(jsonb_build_object(
          'field_id', r.id, 'slot', r.slot, 'type', r.field_type, 'pii', r.pii_class
        ) ORDER BY f.ordinality) AS entries, count(*) = count(r.id) AS complete
        FROM jsonb_array_elements(p.spec -> 'fields') WITH ORDINALITY AS f(field, ordinality)
        LEFT JOIN public.registry_fields AS r
          ON (r.project_id, r.event_type_id, r.id) = (p.project_id, p.event_type_id, f.field ->> 'id')
      ) AS fields
    )
    INSERT INTO public.registry_project_snapshots (project_id, bundle)
    SELECT $1::bigint, jsonb_build_object(
      'specs', jsonb_agg(source ORDER BY template_id, version),
      'storage', jsonb_build_object('version', 1,
        'parsers', jsonb_agg(storage ORDER BY template_id, version)
      )
    )
    FROM parsers
    HAVING bool_and(complete)
    RETURNING snapshot_version::text AS version
    """,
    [project, target.template_id, version])?
  case snapshots do
    [snapshot] ->
      let receipt = Map.get(snapshot, "version")
      let inserted = Pg.execute(conn,
        """
        INSERT INTO public.registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        VALUES ($1::bigint, $2, $3::bigint, $4::bigint)
        """,
        [project, target.template_id, version, receipt])?
      if inserted != 1 do
        return Err("registry did not insert live membership")
      end
      Option.ok_or(String.to_int(receipt), "invalid registry snapshot receipt")
    [] -> Err("registry snapshot is missing storage metadata for a live parser field")
    _ -> Err("registry did not return one snapshot")
  end
end

fn set_project(conn :: borrow PgConn, project :: Int) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project}"])?
  Ok(())
end

fn authorized_draft(target :: PublishTarget, raw :: String) -> ParserDraft!String do
  if target.project_id < 1 || target.project_id > 4294967295 do
    return Err("invalid registry project")
  end
  let draft = read_draft(raw)?
  if draft.template_id != target.template_id
    || draft.origin != target.origin
    || draft.status != target.status
    || draft.release_commit != target.release_commit do
    return Err("parser draft differs from the authorized publish target")
  end
  Ok(draft)
end

type RegistryPublication do
  RegisteredDraft
  LandedStage(StagedLandingEvidence)
end

fn check_landed_publication(conn :: borrow PgConn, publication :: RegistryPublication) -> Unit!String do
  case publication do
    RegisteredDraft -> Ok(())
    LandedStage(expected) ->
      let request = StagedLandingRequest { scope: expected.receipt.scope, landed: expected.landed }
      let outcome = read_landing_in_transaction(conn, request)?
      let current = selected_stage(outcome, expected.receipt.stage_id)?
      if current != expected do
        return Err("staged parser landing changed during validation")
      end
      Ok(())
  end
end

fn register_landed_template(conn :: borrow PgConn, project :: String,
  template :: String, raw :: String) -> Unit!String do
  let _ = Pg.execute(conn, """
    INSERT INTO public.registry_templates (project_id, id, source, match_pattern)
    SELECT $1::bigint, $2, parsed->'source', parsed->'match'
    FROM (SELECT $3::jsonb AS parsed) AS spec
    ON CONFLICT (project_id, id) DO NOTHING
    """, [project, template, raw])?
  Ok(())
end

fn publish_authorized(pool :: PoolHandle,
  clickhouse :: PublishClickHouse,
  target :: PublishTarget,
  raw :: String,
  publication :: RegistryPublication,
  context :: ParserContext) -> Int!String do
  let draft = authorized_draft(target, raw)?
  let project = "#{target.project_id}"
  let previous = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    set_project(conn, target.project_id)?
    check_landed_publication(conn, publication)?
    case publication do
      LandedStage(_) ->
        let rows = Pg.query(conn, """
          SELECT 1 FROM public.registry_templates WHERE (project_id, id) = ($1::bigint, $2)
          """, [project, target.template_id])?
        if List.length(rows) == 0 do return Ok(None) end
      RegisteredDraft -> ()
    end
    check_authority(conn, target, draft, raw, false)
  end)?
  case previous do
    Some(snapshot) -> Ok(snapshot)
    None ->
      check_tests(clickhouse, target.project_id, draft, raw, context)?
      Repo.transaction(pool, fn(conn :: borrow PgConn) do
        set_project(conn, target.project_id)?
        check_landed_publication(conn, publication)?
        lock_registry_publish(conn, target.project_id)?
        case publication do
          LandedStage(_) -> register_landed_template(conn, project, target.template_id, raw)?
          RegisteredDraft -> ()
        end
        store_version(conn, target, draft, raw)
      end)
  end
end

pub fn publish_draft(pool :: PoolHandle,
  clickhouse :: PublishClickHouse,
  target :: PublishTarget,
  raw :: String,
  context :: ParserContext) -> Int!String do
  publish_authorized(pool, clickhouse, target, raw, RegisteredDraft, context)
end

fn selected_stage(outcome :: StagedLandingResult, stage_id :: Int) -> StagedLandingEvidence!String do
  case outcome do
    LandingFound(evidence) when evidence.receipt.stage_id == stage_id -> Ok(evidence)
    _ -> Err("staged parser landing is missing or ambiguous")
  end
end

## The caller supplies the verified tracked-branch commit, repository name, and current publish target.
pub fn publish_landed_draft(pool :: PoolHandle,
  clickhouse :: PublishClickHouse,
  target :: PublishTarget,
  request :: LandedPublishRequest,
  context :: ParserContext) -> Int!String do
  if target.release_commit != Some(request.commit_sha) || request.stage_id <= 0 do
    return Err("staged landing differs from the authorized publish target")
  end
  let scope = StagedSpecScope {
    org_id: request.org_id, project_id: target.project_id, repo_id: request.repository_id,
    service_id: request.service_id, deletion_epoch: request.deletion_epoch
  }
  let site = StagedIndexSite {
    commit_sha: request.commit_sha, extractor_version: request.extractor_version, path: request.path,
    blob_sha: request.blob_sha, site_id: request.site_id, skeleton_hash: request.skeleton_hash
  }
  let landing = StagedLandingRequest { scope: scope, landed: site }
  let outcome = read_landing(pool, landing)?
  let evidence = selected_stage(outcome, request.stage_id)?
  let raw = rebind_callsite_draft(evidence.draft_json, request.repo, evidence.landed.path,
    evidence.landed_line, evidence.landed_symbol, evidence.landed_logger, evidence.landed.commit_sha, target.status)?
  publish_authorized(pool, clickhouse, target, raw, LandedStage(evidence), context)
end
