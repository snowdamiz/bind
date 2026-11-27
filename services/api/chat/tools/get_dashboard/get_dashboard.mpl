from ChatToolContract import ChatToolCall, ChatToolKind
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from RecordJson import JsonValue, parse_json_value

fn projection() -> String do
  """
  WITH head AS (
    SELECT revision.snapshot
    FROM public.dashboards AS dashboard
    JOIN public.dashboard_revisions AS revision
      ON (revision.project_id, revision.revision) = (dashboard.project_id, dashboard.head_revision)
    WHERE dashboard.project_id = $1::bigint
  ), ordered_pages AS (
    SELECT page.spec, row_number() OVER (ORDER BY
      CASE WHEN jsonb_typeof(page.spec->'order') = 'number' THEN page.spec->'order' END,
      page.position) AS page_pos
    FROM head, jsonb_array_elements(snapshot->'pages') WITH ORDINALITY AS page(spec, position)
    WHERE jsonb_typeof(page.spec->'id') = 'string'
  ), selection AS (
    SELECT $2 = '' OR EXISTS (SELECT FROM ordered_pages WHERE spec->>'id' = $2) AS include_details
  ), pages AS (
    SELECT ordered_pages.*
    FROM ordered_pages, selection
    WHERE $2 = '' OR spec->>'id' = $2 OR NOT selection.include_details
  ), sections AS (
    SELECT page_pos, section.position AS section_pos, pages.spec->'id' AS page_id, section.spec
    FROM pages, selection,
      jsonb_array_elements(CASE WHEN jsonb_typeof(pages.spec->'sections') = 'array'
        THEN pages.spec->'sections' END) WITH ORDINALITY AS section(spec, position)
    WHERE selection.include_details AND jsonb_typeof(section.spec->'id') = 'string'
  ), items AS (
    SELECT page_pos, section_pos, placement.position AS item_pos, page_id,
      sections.spec->'id' AS section_id, item.spec
    FROM sections
    CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(sections.spec->'items') = 'array'
      THEN sections.spec->'items' END) WITH ORDINALITY AS placement(id, position)
    JOIN (SELECT item.spec FROM head, jsonb_array_elements(snapshot->'items') AS item(spec)) AS item
      ON item.spec->'id' = placement.id
    WHERE jsonb_typeof(placement.id) = 'string'
    ORDER BY page_pos, section_pos, item_pos
    LIMIT 61
  ), entries AS (
    SELECT 0 AS kind, page_pos, 0::bigint AS section_pos, 0::bigint AS item_pos,
      NULL::jsonb AS page_id, NULL::jsonb AS section_id, spec FROM pages
    UNION ALL
    SELECT 1, page_pos, section_pos, 0, page_id, NULL::jsonb, spec FROM sections
    UNION ALL
    SELECT 2, page_pos, section_pos, item_pos, page_id, section_id, spec FROM items
  ), projected AS (
    SELECT kind, page_pos, section_pos, item_pos,
      jsonb_strip_nulls(jsonb_build_object(
        'id', spec->'id',
        'page_id', page_id,
        'section_id', section_id,
        'title', CASE WHEN jsonb_typeof(spec->'title') = 'string' THEN spec->'title' END,
        'description', CASE WHEN jsonb_typeof(spec->'description') = 'string' THEN spec->'description' END,
        'primitive', CASE WHEN kind = 2 AND jsonb_typeof(spec->'primitive') = 'string'
                          THEN spec->'primitive' END,
        'archetype', CASE WHEN kind = 2 AND jsonb_typeof(spec#>'{provenance,archetype}') = 'string'
                          THEN spec#>'{provenance,archetype}' END,
        'ownership', CASE WHEN jsonb_typeof(spec->'ownership') = 'object' THEN jsonb_build_object(
          'origin', CASE WHEN spec#>>'{ownership,origin}' IN ('agent', 'user', 'system')
                         THEN spec#>'{ownership,origin}' END,
          'pinned', CASE WHEN jsonb_typeof(spec#>'{ownership,pinned}') = 'boolean'
                         THEN spec#>'{ownership,pinned}' END,
          'user_modified', CASE WHEN jsonb_typeof(spec#>'{ownership,user_modified}') = 'array' THEN
            jsonb_path_query_array(spec, 'strict $.ownership.user_modified[*] ? (
              @.type() == "string" && @ like_regex "^[a-z][a-z0-9_]*([.][a-z][a-z0-9_]*)*$"
            )') END
        ) END
      ))::text AS entry
    FROM entries
  ), bounded AS (
    SELECT *,
      sum(octet_length(entry) + 1) OVER (ORDER BY kind, page_pos, section_pos, item_pos)
        <= $3::integer - octet_length('{"pages":[],"sections":[],"items":[],"truncated":false}')
      AND count(*) FILTER (WHERE kind = 2) OVER (ORDER BY kind, page_pos, section_pos, item_pos)
        <= 60 AS fits
    FROM projected
  ), output AS (
    SELECT
      string_agg(entry, ',' ORDER BY page_pos) FILTER (WHERE kind = 0 AND fits) AS pages,
      string_agg(entry, ',' ORDER BY page_pos, section_pos) FILTER (WHERE kind = 1 AND fits) AS sections,
      string_agg(entry, ',' ORDER BY page_pos, section_pos, item_pos) FILTER (WHERE kind = 2 AND fits) AS items,
      coalesce(bool_or(NOT fits), false) AS truncated
    FROM bounded
  )
  SELECT '{"pages":[' || coalesce(pages, '') || ']' ||
    CASE WHEN include_details THEN
      ',"sections":[' || coalesce(sections, '') || '],"items":[' || coalesce(items, '') || ']'
    ELSE '' END ||
    ',"truncated":' || truncated::text || '}' AS body
  FROM output, selection
  """
end

fn page_filter(invocation :: ChatToolCall) -> String!String do
  if invocation.tool != GetDashboard do
    return Err("invalid_dashboard_call")
  end
  if !Map.has_key(invocation.arguments, "page_id") do
    return Ok("")
  end
  case Map.get(invocation.arguments, "page_id") do
    JsonString(id) -> Ok(id)
    _ -> Err("invalid_dashboard_call")
  end
end

## The byte ceiling conservatively bounds tokens before the caller's model guard.
pub fn get_dashboard(pool :: PoolHandle,
  scope :: ChatToolScope,
  invocation :: ChatToolCall) -> JsonValue!String do
  let page = page_filter(invocation)?
  let byte_limit = 3000
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
    let _ = authorize_chat_tool_read(conn, scope)?
    let rows = Pg.query(conn, projection(), ["#{scope.project_id}", page, "#{byte_limit}"])?
    case rows do
      [row] -> Ok(Map.get(row, "body"))
      _ -> Err("dashboard_read_unavailable")
    end
  end)
  let body = Result.map_err(result, fn reason ->
    if reason == "chat_scope_denied" do reason else "dashboard_read_unavailable" end
  end)?
  if Bytes.length(Bytes.from_utf8(body)) > byte_limit do
    return Err("dashboard_read_unavailable")
  end
  Result.map_err(parse_json_value(body), fn _ -> "dashboard_read_unavailable" end)
end
