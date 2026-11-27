from DriftImpact import DriftBaseSitePin, DriftRegistryProjection
from DriftPinnedIndex import DriftFileRevision

fn registry_rows(conn :: borrow PgConn,
  pin :: DriftBaseSitePin) -> List<Map<String, String>>!String do
  let file = pin.file
  let project = "#{file.project_id}"
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [file.org_id, project])?
  Pg.query(conn,
    """
    WITH authority AS MATERIALIZED (
      SELECT mapping.project_id, mapping.repo_id
      FROM public.services mapping
      CROSS JOIN public.deletion_read_snapshot($1::bigint) journal
      WHERE (mapping.project_id, mapping.repo_id, mapping.service_id) = ($1::bigint, $2::bigint, $9)
        AND journal.decision = 'exclude_records' AND journal.epoch = $8::bigint
        AND jsonb_array_length(journal.rec_seqs) <= 1024
        AND current_user = 'bind_worker'
        AND row_security_active('public.services'::regclass)
        AND row_security_active('public.repo_snapshots'::regclass)
        AND row_security_active('public.chat_code_template_sites'::regclass)
        AND row_security_active('public.registry_parser_specs'::regclass)
    ), published AS MATERIALIZED (
      SELECT template.storage_id, template.event_type_id, site.skeleton,
             spec.spec->'match' AS pattern, spec.spec->'fields' AS fields
      FROM authority
      JOIN public.repo_snapshots snapshot USING (project_id, repo_id)
      JOIN public.repo_file_indexes file
        ON (file.project_id, file.repo_id, file.extractor_version) =
           (snapshot.project_id, snapshot.repo_id, snapshot.extractor_version)
        AND file.id = ANY(snapshot.file_index_ids)
      JOIN public.callsites site
        ON (site.project_id, site.repo_id, site.file_index_id) = (file.project_id, file.repo_id, file.id)
      JOIN public.chat_code_template_sites link
        ON (link.project_id, link.repo_id, link.file_index_id, link.site_id) =
           (site.project_id, site.repo_id, site.file_index_id, site.site_id)
      JOIN public.registry_templates template
        ON (template.project_id, template.id) = (link.project_id, link.template_id)
      JOIN public.registry_live_versions live
        ON (live.project_id, live.template_id) = (template.project_id, template.id)
      JOIN public.registry_parser_specs spec
        ON (spec.project_id, spec.template_id, spec.version, spec.event_type_id) =
           (live.project_id, live.template_id, live.parser_version, template.event_type_id)
      WHERE (snapshot.commit_sha, snapshot.extractor_version) = ($3::public.repo_git_sha, $4::integer)
        AND (file.path, file.blob_sha, site.site_id) = ($5::public.repo_relative_path, $6::public.repo_git_sha, $7::public.callsite_uint64)
        AND template.status IN ('active', 'provisional')
        AND spec.spec->>'status' IN ('active', 'provisional')
        AND spec.valid_from_commit = snapshot.commit_sha
        AND template.match_pattern = spec.spec->'match'
        AND (template.source - 'valid_from_commit') = ((spec.spec->'source') - 'valid_from_commit')
      LIMIT 2
    ), bounded AS (
      SELECT *, octet_length(skeleton::text) + octet_length(pattern::text) + octet_length(fields::text) <= 262144 AS fits
      FROM published
    )
    SELECT storage_id::text AS template, event_type_id,
           CASE WHEN fits THEN skeleton::text END AS skeleton,
           CASE WHEN fits THEN pattern::text END AS pattern,
           CASE WHEN fits THEN fields::text END AS fields
    FROM authority LEFT JOIN bounded ON true
    """,
    [
      project,
      "#{file.origin_repo_id}",
      file.commit_sha,
      "#{file.extractor_version}",
      file.path,
      pin.blob_sha,
      U64.to_string(pin.site_id),
      "#{file.deletion_epoch}",
      pin.service_id
    ])
end

fn text_holes(skeleton :: Json, pattern :: Json) -> Option<Map<String, Int>>!String do
  if Json.as_string(Json.object_get(pattern, "kind")?)? != "text" do
    return Ok(None)
  end
  let parts = Json.object_get(pattern, "segments")?
  let size = Json.array_length(skeleton)?
  if size > 512 || size != Json.array_length(parts)? do
    return Ok(None)
  end
  let names = for index in 0..size do
    let site = Json.array_get(skeleton, index)?
    let parser = Json.array_get(parts, index)?
    case (Json.object_get(site, "lit"), Json.object_get(parser, "lit")) do
      (Ok(left), Ok(right)) ->
        if Json.as_string(left)? != Json.as_string(right)? do
          return Ok(None)
        end
        []
      (Err(_), Err(_)) ->
        let number = Json.as_int(Json.object_get(site, "hole")?)?
        let name = Json.as_string(Json.object_get(parser, "hole")?)?
        if number < 0 || name == "" do
          return Err("invalid drift parser binding")
        end
        [(name, number)]
      _ -> return Ok(None)
    end
  end
  let entries = List.flatten(names)
  let found = Map.from_list(entries)
  if Map.size(found) != List.length(entries) do
    return Ok(None)
  end
  Ok(Some(found))
end

fn field_bindings(row :: Map<String, String>) -> Map<Int, String>!String do
  let skeleton = Json.parse(Map.get(row, "skeleton"))?
  let pattern = Json.parse(Map.get(row, "pattern"))?
  let holes = case text_holes(skeleton, pattern)? do
    Some(holes) -> holes
    None -> return Ok(Map.new())
  end
  let fields = Json.parse(Map.get(row, "fields"))?
  let size = Json.array_length(fields)?
  if size > 256 do
    return Err("drift parser binding limit exceeded")
  end
  let selected = for index in 0..size do
    let field = Json.array_get(fields, index)?
    let source = Json.object_get(field, "from")?
    case Json.object_get(source, "hole") do
      Err(_) -> []
      Ok(value) ->
        let name = Json.as_string(value)?
        if !Map.has_key(holes, name) do
          return Err("drift parser references an unknown hole")
        end
        let id = Json.as_string(Json.object_get(field, "id")?)?
        [(Map.get(holes, name), id)]
    end
  end
  let entries = List.flatten(selected)
  let unambiguous = List.filter(entries,
    fn((hole, _)) -> List.length(List.filter(entries,
      fn((other, _)) -> other == hole end)) == 1 end)
  Ok(Map.from_list(unambiguous))
end

## The analyzer has already verified the origin installation and service path.
## Read the same indexed base and the parser published for that exact commit.
pub fn read_drift_registry(pool :: PoolHandle,
  pin :: DriftBaseSitePin) -> Option<DriftRegistryProjection>!String do
  let file = pin.file
  if file.revision != MergeBaseFile do
    return Err("drift registry requires a merge-base pin")
  end
  let rows = Repo.transaction(pool, fn(conn :: borrow PgConn) -> registry_rows(conn, pin) end)?
  case rows do
    [] -> Err("drift registry authority unavailable")
    [row] when Map.get(row, "template") != "" -> Ok(Some(DriftRegistryProjection {
      site: pin,
      template_id: U64.parse(Map.get(row, "template"))?,
      event_type_id: Map.get(row, "event_type_id"),
      fields_by_hole: field_bindings(row)?,
      last_template: None,
      protected_event: None
    }))
    _ -> Ok(None)
  end
end
