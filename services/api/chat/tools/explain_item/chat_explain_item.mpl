from ChatToolContract import ChatToolCall, ChatToolKind, chat_argument_json
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn read_item(conn :: borrow PgConn, scope :: ChatToolScope, item_id :: String) -> String!String do
  let authority = Result.map_err(authorize_chat_tool_read(conn, scope), fn _ -> "chat_scope_denied" end)?
  let rows = Result.map_err(Pg.query(conn,
    """
    WITH basis AS MATERIALIZED (
      SELECT registry_epoch, deletion_epoch FROM public.dashboard_save_basis($1::bigint)
      WHERE decision = 'exclude_records' AND deletion_epoch = $4::bigint
    ), live AS MATERIALIZED (
      SELECT head_revision AS revision, snapshot FROM basis
      JOIN public.dashboards dashboard ON dashboard.project_id = $1::bigint
      JOIN public.dashboard_revisions rev
        ON (rev.project_id, rev.revision) = (dashboard.project_id, dashboard.head_revision)
    ), at_cutoff AS MATERIALIZED (
      SELECT rev.revision, rev.snapshot FROM live
      CROSS JOIN LATERAL (
        SELECT entry.revision FROM public.dashboard_changelog entry
        WHERE entry.project_id = $1::bigint AND entry.revision <= live.revision
          AND extract(epoch FROM entry.created_at) * 1000000000 <= $3::bigint
        ORDER BY entry.revision DESC LIMIT 1
      ) entry
      JOIN public.dashboard_revisions rev ON (rev.project_id, rev.revision) = ($1::bigint, entry.revision)
    ), visible_items AS MATERIALIZED (
      SELECT items.spec FROM live CROSS JOIN at_cutoff
      CROSS JOIN LATERAL jsonb_array_elements(at_cutoff.snapshot->'items') AS items(spec)
      WHERE items.spec->>'id' COLLATE "C" ~ '^itm_[A-Za-z0-9]{4,64}$'
        AND (live.revision = at_cutoff.revision OR live.snapshot->'items'
          @> jsonb_build_array(jsonb_build_object('id', items.spec->>'id')))
    ), selected AS MATERIALIZED (
      SELECT spec - 'validation' AS spec, spec->'validation' AS validation,
        octet_length((spec - 'validation')::text) > 32768 AS oversized
      FROM visible_items WHERE spec->>'id' = $2 LIMIT 1
    ), nearest AS (
      SELECT left(spec->>'title', 72) AS title, spec->>'id' AS id,
        (SELECT max(n) FROM generate_series(0, least(length($2), length(spec->>'id'))) AS prefix(n)
          WHERE left(lower(spec->>'id'), n) = left(lower($2), n)) AS prefix_length
      FROM visible_items
      WHERE NOT EXISTS (SELECT FROM selected) AND jsonb_typeof(spec->'title') = 'string'
      ORDER BY prefix_length DESC, abs(length(spec->>'id') - length($2)), (spec->>'id') COLLATE "C" LIMIT 5
    ), refs AS (
      SELECT DISTINCT ref.value #>> '{}' AS id
      FROM selected
      CROSS JOIN LATERAL jsonb_path_query(
        CASE WHEN NOT oversized THEN jsonb_build_array(spec->'query', spec #> '{config,bindings}')
          ELSE '[]'::jsonb END,
        'strict $.** ? (@.type() == "object")'
      ) node(value)
      CROSS JOIN LATERAL jsonb_each(node.value) member
      CROSS JOIN LATERAL jsonb_array_elements(
        CASE jsonb_typeof(member.value) WHEN 'array' THEN member.value
          ELSE jsonb_build_array(member.value) END
      ) ref(value)
      WHERE member.key IN ('event', 'events', 'field', 'fields', 'group_by', 'entity')
        AND jsonb_typeof(ref.value) = 'string'
        AND (ref.value #>> '{}') COLLATE "C" ~ '^(evt|fld|ent)_[A-Za-z0-9]{1,64}$'
    ), named_refs AS MATERIALIZED (
      SELECT refs.id, left(coalesce(event.name, field.name, entity.name), 64) AS label
      FROM refs
      LEFT JOIN public.registry_event_types event ON (event.project_id, event.id) = ($1::bigint, refs.id)
      LEFT JOIN public.registry_fields field ON (field.project_id, field.id) = ($1::bigint, refs.id)
        AND field.retired_at IS NULL
      LEFT JOIN public.registry_entities entity ON (entity.project_id, entity.id) = ($1::bigint, refs.id)
    ), evidence_basis AS (
      SELECT selected.validation, selected.spec->'query'->>'kind' AS kind,
        selected.oversized,
        NOT EXISTS (SELECT FROM named_refs WHERE label IS NULL) AS references_current,
        -- The dashboard writer must attest the basis of this stored execution.
        coalesce(validation->'basis' @> jsonb_build_object(
          'registry_epoch', registry_epoch, 'deletion_epoch', deletion_epoch), false) AS samples_current,
        coalesce(validation #> '{basis,deletion_epoch}' = to_jsonb(deletion_epoch),
          deletion_epoch = 0) AS metrics_current
      FROM selected CROSS JOIN basis
      WHERE jsonb_typeof(validation->'queries') = 'array'
    ), evidence AS (
      SELECT query.spec, query.position, samples_current AND references_current AND NOT oversized AS publish_samples
      FROM evidence_basis
      CROSS JOIN LATERAL jsonb_array_elements(validation->'queries') WITH ORDINALITY AS query(spec, position)
      WHERE metrics_current AND position <= 4
    ), samples AS (
      SELECT row.spec, row.position FROM evidence
      CROSS JOIN evidence_basis
      CROSS JOIN LATERAL jsonb_array_elements(
        CASE WHEN evidence.publish_samples AND evidence_basis.kind IN
          ('scalar', 'series', 'breakdown', 'funnel', 'retention', 'distribution')
          AND jsonb_typeof(evidence.spec->'sample_rows') = 'array' THEN evidence.spec->'sample_rows'
          ELSE '[]'::jsonb END
      ) WITH ORDINALITY AS row(spec, position)
      WHERE evidence.position = 1 AND row.position <= 10 AND octet_length(row.spec::text) <= 1024
    ), history_window AS MATERIALIZED (
      SELECT entry.revision, entry.created_at, entry.actor_kind, entry.changes, entry.reverts_revision
      FROM at_cutoff CROSS JOIN selected
      CROSS JOIN LATERAL (
        SELECT * FROM public.dashboard_changelog entry
        WHERE entry.project_id = $1::bigint AND entry.revision <= at_cutoff.revision
          AND extract(epoch FROM entry.created_at) * 1000000000 <= $3::bigint
        ORDER BY entry.revision DESC LIMIT 65
      ) entry
    ), history AS (
      SELECT entry.revision, entry.created_at, entry.actor_kind, entry.reverts_revision,
        left(change.spec->>'op', 32) AS op,
        CASE WHEN jsonb_typeof(change.spec->'reason') = 'string' THEN left(change.spec->>'reason', 96) END AS reason
      FROM (SELECT * FROM history_window ORDER BY revision DESC LIMIT 64) entry
      CROSS JOIN LATERAL (
        SELECT spec FROM jsonb_array_elements(entry.changes) AS change(spec)
        WHERE spec->>'item' = $2 OR (spec->>'kind' = 'item' AND spec->>'id' = $2)
          OR spec->'items' @> jsonb_build_array($2::text)
        LIMIT 1
      ) change
      ORDER BY entry.revision DESC LIMIT 9
    )
    SELECT jsonb_build_object(
      'item', CASE WHEN selected.oversized THEN
        jsonb_build_object('id', $2::text, 'title', left(selected.spec->>'title', 72),
          'primitive', left(selected.spec->>'primitive', 32))
        ELSE selected.spec END,
      'oversized', selected.oversized,
      'revision', (SELECT revision::text FROM at_cutoff),
      'nearest', coalesce((SELECT jsonb_agg(jsonb_build_object('title', title, 'id', id)
        ORDER BY prefix_length DESC, abs(length(id) - length($2)), id COLLATE "C") FROM nearest), '[]'::jsonb),
      'labels', (SELECT jsonb_object_agg(id, label) FROM named_refs),
      'references_current', NOT EXISTS (SELECT FROM named_refs WHERE label IS NULL),
      'validation_status', (SELECT CASE
        WHEN NOT metrics_current THEN 'unverified_deletion_basis'
        WHEN NOT references_current OR NOT samples_current OR oversized THEN 'historical'
        ELSE 'current' END FROM evidence_basis),
      'query_count', (SELECT jsonb_array_length(validation->'queries') FROM evidence_basis WHERE metrics_current),
      'warning_count', (SELECT jsonb_array_length(validation->'warnings') FROM evidence_basis
        WHERE metrics_current AND jsonb_typeof(validation->'warnings') = 'array'),
      'metrics', (SELECT jsonb_agg(jsonb_build_object(
        'row_count', CASE WHEN jsonb_typeof(spec->'row_count') = 'number'
          AND length(spec->>'row_count') <= 8 THEN spec->'row_count' END,
        'duration_ms', CASE WHEN jsonb_typeof(spec->'duration_ms') = 'number'
          AND length(spec->>'duration_ms') <= 8 THEN spec->'duration_ms' END,
        'long_range', CASE WHEN jsonb_typeof(spec->'long_range') = 'boolean' THEN spec->'long_range' END
      ) ORDER BY position) FROM evidence),
      'samples', (SELECT jsonb_agg(spec ORDER BY position) FROM samples),
      'history', (SELECT jsonb_agg(jsonb_build_object(
        'revision', revision::text, 'actor', actor_kind, 'op', op, 'reason', reason,
        'reverts_revision', reverts_revision::text,
        'created_at', to_char(created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      ) ORDER BY revision DESC) FROM (SELECT * FROM history ORDER BY revision DESC LIMIT 8) entries),
      'history_truncated', (SELECT count(*) > 64 FROM history_window) OR (SELECT count(*) > 8 FROM history)
    )::text AS body, basis.registry_epoch::text AS registry_epoch FROM basis LEFT JOIN selected ON true
    """,
    ["#{scope.project_id}", item_id, "#{scope.cutoff_ns}", "#{authority.deletion_epoch}"]),
    fn _ -> "explain_item_unavailable" end)?
  case rows do
    [] -> Err("chat_scope_denied")
    [row] ->
      let current = Result.map_err(authorize_chat_tool_read(conn, scope), fn _ -> "chat_scope_denied" end)?
      if current.deletion_epoch != authority.deletion_epoch do return Err("chat_scope_denied") end
      let final_basis = Pg.query(conn,
        """
        SELECT registry_epoch::text AS epoch FROM public.dashboard_save_basis($1::bigint)
        WHERE decision = 'exclude_records' AND deletion_epoch = $2::bigint
        """,
        ["#{scope.project_id}", "#{current.deletion_epoch}"])?
      case final_basis do
        [] -> Err("chat_scope_denied")
        [basis] when Map.get(basis, "epoch") == Map.get(row, "registry_epoch") -> Ok(Map.get(row, "body"))
        _ -> Err("explain_item_unavailable")
      end
    _ -> Err("explain_item_unavailable")
  end
end

## Returns bounded JSON data for the chat runner's redaction and tool-result framing.
pub fn run_explain_item(pool :: PoolHandle, scope :: ChatToolScope, invocation :: ChatToolCall) -> String!String do
  if invocation.tool != ChatToolKind.ExplainItem do return Err("invalid_explain_item_call") end
  let item_id = case Result.and_then(chat_argument_json(invocation, "item_id"), parse_json_value) do
    Ok(JsonString(id)) when Regex.is_match(~r/\Aitm_[A-Za-z0-9]{4,64}\z/, id) -> id
    _ -> return Err("invalid_explain_item_call")
  end
  let raw = Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY", [])?
    read_item(conn, scope, item_id)
  end), fn code -> if code == "chat_scope_denied" do code else "explain_item_unavailable" end end)?
  Result.map_err(explain_item_model(raw), fn _ -> "explain_item_unavailable" end)
end

fn fields(value :: JsonValue) -> List<(String, JsonValue)> do
  case value do
    JsonObject(members) -> members
    _ -> []
  end
end

fn member(value :: JsonValue, key :: String) -> JsonValue do
  case List.find(fields(value), fn((name, _)) -> name == key end) do
    Some((_, value)) -> value
    None -> JsonNull
  end
end

fn array(value :: JsonValue) -> List<JsonValue> do
  case value do
    JsonArray(items) -> items
    _ -> []
  end
end

fn string(value :: JsonValue) -> String do
  case value do
    JsonString(text) -> text
    _ -> ""
  end
end

fn byte_length(text :: String) -> Int = Bytes.length(Bytes.from_utf8(text))

fn clean_text(text :: String) -> String do
  if Regex.is_match(~r/(?is)\A\s*(select\s+.+\s+from\s|with\s+.+\s+as\s*\()/, text) do
    return "[query text withheld]"
  end
  Regex.replace(~r/(?i)\b[sifbt][0-9]{2}\b/, text, "[field]")
end

fn bounded_text(text :: String, budget :: Int) -> JsonValue do
  let clean = clean_text(text)
  if byte_length(Json.encode_string(clean)) <= budget do
    JsonString(clean)
  else
    JsonString(String.slice(clean, 0, (budget - 5) / 6) <> "…")
  end
end

fn safe_key(key :: String) -> Bool do
  !Regex.is_match(
    ~r/(?i)\A(?:[sifbt][0-9]{2}|extra|sql|(?:compiled|logical|executed|query)_?sql|(?:storage_?)?slots?|storage_id|parameters|sample_rows|validation|basis|registry_epoch|registry_snapshot|deletion_epoch|project_id|org_id|organization_id|tenant_id|shard_id|user_id|thread_id|turn_id|cutoff_ns)\z/,
    key)
end

fn public_spec(value :: JsonValue) -> JsonValue do
  case value do
    JsonObject(members) -> JsonObject(List.flat_map(members, fn((key, child)) ->
      if safe_key(key) do [(key, public_spec(child))] else [] end
    end))
    JsonArray(items) -> JsonArray(List.map(items, public_spec))
    JsonString(text) -> JsonString(clean_text(text))
    _ -> value
  end
end

fn model_item(spec :: JsonValue) -> (JsonValue, Bool) do
  let core = [
    ("id", member(spec, "id")),
    ("title", bounded_text(string(member(spec, "title")), 164)),
    ("primitive", bounded_text(string(member(spec, "primitive")), 40))
  ]
  let optional = ["provenance", "description", "query", "config", "layout", "ownership", "link", "spec_version"]
  let projected = List.reduce(optional, (core, false), fn((kept, truncated), key) do
    let child = member(spec, key)
    if child == JsonNull do
      (kept, truncated)
    else
      let candidate = kept ++ [(key, public_spec(child))]
      if fits(JsonObject(candidate), 930) do (candidate, truncated) else (kept, true) end
    end
  end)
  (JsonObject(Tuple.first(projected)), Tuple.second(projected))
end

fn fits(value :: JsonValue, budget :: Int) -> Bool do
  case encode_json_value(value) do
    Ok(encoded) -> byte_length(encoded) <= budget
    Err(_) -> false
  end
end

fn fit_array(values :: List<JsonValue>, budget :: Int) -> (JsonValue, Bool) do
  let bounded = List.reduce(values, ([], false), fn((kept, truncated), value) do
    let candidate = kept ++ [value]
    if !truncated && fits(JsonArray(candidate), budget) do (candidate, false) else (kept, true) end
  end)
  (JsonArray(Tuple.first(bounded)), Tuple.second(bounded))
end

fn label(labels :: JsonValue, value :: JsonValue) -> String do
  let id = string(value)
  let display = string(member(labels, id))
  if display != "" do display else id end
end

fn names(labels :: JsonValue, values :: List<JsonValue>) -> String do
  String.join(List.filter(List.map(values, fn value -> label(labels, value) end), fn text -> text != "" end), ", ")
end

fn measure_text(labels :: JsonValue, measure :: JsonValue) -> String do
  let name = string(member(measure, "name"))
  let field = label(labels, member(measure, "field"))
  let agg = string(member(measure, "agg"))
  if member(measure, "formula") != JsonNull do
    "formula for " <> name
  else if field != "" do
    agg <> " of " <> field
  else
    agg
  end
end

fn query_summary(item :: JsonValue, labels :: JsonValue) -> JsonValue do
  let query = member(item, "query")
  let kind = string(member(query, "kind"))
  let source = member(query, "source")
  let events = names(labels, [member(source, "event")] ++ array(member(source, "events")))
  let measures = String.join(List.map(List.take(array(member(query, "measures")), 3),
    fn measure -> measure_text(labels, measure) end), ", ")
  let groups = names(labels, List.take(array(member(query, "group_by")), 3))
  let time = member(query, "time")
  let range = string(member(time, "range"))
  let interval = string(member(time, "interval"))
  let filters = List.length(array(member(query, "filters")))
  let action = case kind do
    "scalar" -> "Calculates a single result"
    "series" -> "Calculates a time series"
    "breakdown" -> "Breaks down results"
    "funnel" -> "Counts entities through steps " <>
      names(labels, List.map(array(member(query, "steps")), fn step -> member(step, "event") end))
    "retention" -> "Measures cohort retention"
    "distribution" -> "Measures the distribution of " <> label(labels, member(query, "field"))
    "rows" -> "Lists event rows"
    "logs" -> "Lists project log records"
    "entities" -> "Ranks entities"
    "entity_timeline" -> "Lists events on an entity timeline"
    _ ->
      if member(query, "sql") != JsonNull || member(query, "logical_sql") != JsonNull || kind == "sql" do
        "Runs a saved logical SQL query"
      else
        case string(member(item, "primitive")) do
          "alert_list" -> "Shows alert rules"
          "note" -> if fields(member(member(item, "config"), "bindings")) != [] do
            "Calculates values for note bindings"
          else "Displays a dashboard note" end
          _ -> "The item has no available query description"
        end
      end
  end
  let subject = if events != "" do " from " <> events
    else if string(member(source, "scope")) == "project" && kind != "logs" do " across project events"
    else "" end
  let aggregation = if measures != "" do " using " <> measures else "" end
  let grouping = if groups != "" do " grouped by " <> groups else "" end
  let window = if range != "" do " over " <> range
    else if member(time, "from") != JsonNull || member(time, "from_ns") != JsonNull do
      " over a fixed time range"
    else "" end
  let buckets = if interval != "" do " with " <> interval <> " buckets" else "" end
  let predicates = if filters > 0 do " with #{filters} filters" else "" end
  let comparison = if string(member(time, "compare")) == "previous_period" do " versus the previous period" else "" end
  bounded_text(action <> subject <> aggregation <> grouping <> window <> buckets <> predicates <> comparison <> ".", 260)
end

fn metric(value :: JsonValue) -> JsonValue do
  case value do
    JsonNumber(number) when Regex.is_match(~r/\A[0-9]{1,8}\z/, number) -> value
    _ -> JsonNull
  end
end

fn validation_meta(raw :: JsonValue) -> JsonValue do
  let status = member(raw, "validation_status")
  if status == JsonNull do return JsonNull end
  let queries = for input in array(member(raw, "metrics")) do
    JsonObject([
      ("row_count", metric(member(input, "row_count"))),
      ("duration_ms", metric(member(input, "duration_ms"))),
      ("long_range", member(input, "long_range"))
    ])
  end
  let (bounded, trimmed) = fit_array(queries, 150)
  let count = member(raw, "query_count")
  JsonObject([("status", status), ("query_count", count), ("warning_count", member(raw, "warning_count")), ("queries", bounded),
    ("truncated", JsonBool(trimmed || count != JsonNull && count != JsonNumber("#{List.length(queries)}")))])
end

fn safe_sample_cell(value :: JsonValue) -> Bool do
  case value do
    JsonNull -> true
    JsonBool(_) -> true
    JsonNumber(number) -> byte_length(number) <= 24
    JsonString(text) -> Regex.is_match(~r/\A-?[0-9]+(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?\z/, text)
      && byte_length(text) <= 24
    _ -> false
  end
end

fn sample_rows(raw :: JsonValue) -> List<JsonValue> do
  List.flat_map(array(member(raw, "samples")), fn row do
    let safe = List.filter(fields(row), fn((key, cell)) ->
      Regex.is_match(~r/\A(?:p?m[0-9]{1,2}|period|period_index|step|entities|cohort_size|returning_entities|is_other|p(?:50|90|95|99))\z/, key)
      && safe_sample_cell(cell)
    end)
    if safe == [] do [] else [JsonObject(safe)] end
  end)
end

fn edit_history(entry :: JsonValue) -> JsonValue do
  JsonObject(List.flat_map(fields(entry), fn((key, value)) do
    if value == JsonNull do
      []
    else
      [(key, if key == "reason" || key == "op" do bounded_text(string(value), 98) else value end)]
    end
  end))
end

fn explain_item_model(raw :: String) -> String!String do
  let body = parse_json_value(raw)?
  let item = member(body, "item")
  if item == JsonNull do
    let nearest = for candidate in array(member(body, "nearest")) do
      JsonObject([("id", member(candidate, "id")), ("title", bounded_text(string(member(candidate, "title")), 164))])
    end
    return encode_json_value(JsonObject([("status", JsonString("item_not_found")), ("nearest", JsonArray(nearest))]))
  end
  let (spec, item_trimmed) = model_item(item)
  let (history, history_trimmed) = fit_array(List.map(array(member(body, "history")), edit_history), 480)
  let (rows, samples_trimmed) = fit_array(sample_rows(body), 280)
  let oversized = member(body, "oversized") == JsonBool(true)
  let result = JsonObject([
    ("status", JsonString("ok")),
    ("revision", member(body, "revision")),
    ("item", spec),
    ("item_truncated", JsonBool(item_trimmed || oversized)),
    ("query_summary", query_summary(item, member(body, "labels"))),
    ("reference_status", JsonString(if oversized do "unchecked"
      else if member(body, "references_current") == JsonBool(true) do "current" else "unavailable" end)),
    ("validation", validation_meta(body)),
    ("sample_rows", rows),
    ("samples_truncated", JsonBool(samples_trimmed)),
    ("changelog", history),
    ("history_truncated", JsonBool(history_trimmed || member(body, "history_truncated") == JsonBool(true)))
  ])
  let output = encode_json_value(result)?
  if byte_length(output) > 2500 do return Err("explain_item_unavailable") end
  Ok(output)
end
