from ParserCheck import PublishClickHouse, check_tests
from ParserDraft import ParserDraft, read_draft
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

fn check_authority(conn :: borrow PgConn,
  target :: PublishTarget,
  draft :: ParserDraft,
  raw :: String,
  lock :: Bool) -> Unit!String do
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
SELECT 1
FROM public.registry_templates AS t
JOIN public.registry_event_types AS e ON e.project_id = t.project_id AND e.id = $3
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
        AND r.pii_class = coalesce(f->>'pii', 'none')
      #{field_lock}
    )
  )
#{authority_lock}
"""
  let rows = Pg.query(conn,
    query,
    ["#{target.project_id}", target.template_id, target.event_type_id, draft.event_name, raw])?
  if List.length(rows) != 1 do
    return Err("parser draft differs from the registered template, source, or event schema")
  end
  Ok(())
end

fn store_version(conn :: borrow PgConn,
  target :: PublishTarget,
  draft :: ParserDraft,
  raw :: String) -> Int!String do
  let project = "#{target.project_id}"
  let version = "#{draft.version}"
  # Serialize bundle construction with other publishes for this project.
  let _ = Pg.query(conn, "SELECT pg_advisory_xact_lock(4708387100000000 + $1::bigint)", [project])?
  check_authority(conn, target, draft, raw, true)?
  let prior = Pg.query(conn,
    """
    SELECT p.version::text AS version, (p.spec_source = $3)::text AS same_source,
      l.published_snapshot_version::text AS snapshot
    FROM public.registry_parser_specs AS p
    LEFT JOIN public.registry_live_versions AS l
      ON (l.project_id, l.template_id, l.parser_version) = (p.project_id, p.template_id, p.version)
    WHERE p.project_id = $1::bigint AND p.template_id = $2
    ORDER BY (p.version = $4::bigint) DESC, p.version DESC LIMIT 1
    """,
    [project, target.template_id, raw, version])?
  for row in prior do
    let previous = Option.ok_or(String.to_int(Map.get(row, "version")),
      "invalid stored parser version")?
    if previous == draft.version && Map.get(row, "same_source") == "true" do
      return Option.ok_or(String.to_int(Map.get(row, "snapshot")),
        "parser version is no longer live")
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
    INSERT INTO public.registry_parser_specs (project_id, template_id, event_type_id, version, spec, spec_source)
    VALUES ($1::bigint, $2, $3, $4::bigint, $5::text::jsonb, $5::text)
    """,
    [project, target.template_id, target.event_type_id, version, raw])?
  if inserted != 1 do
    return Err("registry did not insert the parser version")
  end
  let snapshots = Pg.query(conn,
    """
    INSERT INTO public.registry_project_snapshots (project_id, bundle)
    SELECT $1::bigint, jsonb_build_object('specs', jsonb_agg(
      coalesce(p.spec_source, p.spec::text) ORDER BY p.template_id, p.version))
    FROM public.registry_parser_specs AS p
    WHERE p.project_id = $1::bigint AND (
      (p.template_id = $2 AND p.version = $3::bigint)
      OR EXISTS (
        SELECT 1 FROM public.registry_live_versions AS l
        WHERE (l.project_id, l.template_id, l.parser_version) = (p.project_id, p.template_id, p.version)
      )
    )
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
    _ -> Err("registry did not return one snapshot")
  end
end

fn set_project(conn :: borrow PgConn, project :: Int) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project}"])?
  Ok(())
end

fn replay_receipt(conn :: borrow PgConn,
  target :: PublishTarget,
  draft :: ParserDraft,
  raw :: String) -> Option<Int>!String do
  let rows = Pg.query(conn,
    """
    SELECT l.published_snapshot_version::text AS snapshot
    FROM public.registry_parser_specs AS p
    JOIN public.registry_live_versions AS l
      ON (l.project_id, l.template_id, l.parser_version) = (p.project_id, p.template_id, p.version)
    WHERE p.project_id = $1::bigint AND p.template_id = $2
      AND p.version = $3::bigint AND p.spec_source = $4
    """,
    ["#{target.project_id}", target.template_id, "#{draft.version}", raw])?
  case rows do
    [] -> Ok(None)
    [row] ->
      let snapshot = Option.ok_or(String.to_int(Map.get(row, "snapshot")),
        "invalid registry snapshot receipt")?
      Ok(Some(snapshot))
    _ -> Err("duplicate live parser receipt")
  end
end

pub fn publish_draft(pool :: PoolHandle,
  clickhouse :: PublishClickHouse,
  target :: PublishTarget,
  raw :: String,
  context :: ParserContext) -> Int!String do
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
  let previous = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      set_project(conn, target.project_id)?
      check_authority(conn, target, draft, raw, false)?
      replay_receipt(conn, target, draft, raw)
    end)
  case previous? do
    Some(snapshot) -> Ok(snapshot)
    None ->
      check_tests(clickhouse, target.project_id, draft, raw, context)?
      Repo.transaction(pool,
        fn(conn :: borrow PgConn) do
          set_project(conn, target.project_id)?
          store_version(conn, target, draft, raw)
        end)
  end
end
