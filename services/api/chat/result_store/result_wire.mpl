from AnswerReferences import AnswerCell, ExecutedAnswerResult
from ChatToolScope import ChatToolScope
from RecordJson import JsonValue, parse_json_value
from ResultAuthority import ResultBasis

## Serializers at the tool boundary supply exact JSON tokens from QueryProjection.
## query_json is the executed IR or logical SQL descriptor for a future re-read.
pub struct QueryResultInput do
  result_id :: String
  deletion_epoch :: Int
  query_json :: String
  from_ns :: Int
  until_ns :: Int
  compiled_sql :: String
  columns_json :: String
  rows_json :: String
  row_count :: Int
  duration_ms :: Int
  model_json :: Option<String>
  source_expires_ns :: Option<Int>
end

## The PreviewDraft adapter encodes its unchanged ItemSpec and ordered query
## evidence. Each evidence entry carries a binding, plan metadata and rows.
pub struct PreviewDraftInput do
  scope :: ChatToolScope
  basis :: ResultBasis
  item_json :: String
  results_json :: String
  fits_dashboard_limits :: Bool
  source_expires_ns :: Option<Int>
end

pub struct StoredModelResult do
  thread_id :: String
  result_id :: String
  model_json :: String
end

pub struct ResultPayload do
  query_json :: String
  from_ns :: String
  until_ns :: String
  web_json :: String
  model_json :: String
  item_json :: String
  source_expires_ns :: String
end

pub fn bytes_in(value :: String) -> Int do
  Bytes.length(Bytes.from_utf8(value))
end

pub fn parse_result_number(result_id :: String) -> Option<String> do
  if Regex.is_match(~r/\Ar[1-9][0-9]{0,8}\z/, result_id) do
    Some(String.slice(result_id, 1, String.length(result_id)))
  else
    None
  end
end

fn json_field(fields :: List<(String, JsonValue)>, key :: String) -> JsonValue!String do
  case List.filter(fields, fn((name, _)) -> name == key end) do
    [(_, value)] -> Ok(value)
    _ -> Err("result_invalid")
  end
end

fn json_array(value :: JsonValue) -> List<JsonValue>!String do
  case value do
    JsonArray(items) -> Ok(items)
    _ -> Err("result_invalid")
  end
end

fn json_string(value :: JsonValue) -> String!String do
  case value do
    JsonString(text) -> Ok(text)
    _ -> Err("result_invalid")
  end
end

fn source_expiry(deadline :: Option<Int>) -> String!String do
  case deadline do
    None -> Ok("")
    Some(value) when value > 0 -> Ok("#{value}")
    _ -> Err("result_invalid")
  end
end

pub fn prepare_query_payload(conn :: borrow PgConn, query :: QueryResultInput,
  cutoff_ns :: Int) -> ResultPayload!String do
  if query.from_ns < 0 || query.from_ns >= query.until_ns || query.until_ns > cutoff_ns
    || query.row_count < 0 || query.row_count > 5000 || query.duration_ms < 0
    || bytes_in(query.query_json) < 2 || bytes_in(query.query_json) > 65536
    || bytes_in(query.compiled_sql) < 1 || bytes_in(query.compiled_sql) > 1048576
    || bytes_in(query.rows_json) > 8388608 || bytes_in(query.columns_json) > 65536 do
    return Err("result_invalid")
  end
  let model = case query.model_json do
    None -> ""
    Some(value) ->
      if bytes_in(value) < 2 || bytes_in(value) > 2000 do return Err("result_invalid") end
      value
  end
  let rows = Result.map_err(Pg.query(conn, """
    WITH wire AS (
        SELECT $1::json AS cols, $2::json AS rows, nullif($3, '')::json AS model,
               $4::integer AS row_count, $5::bigint AS duration_ms, $6::text AS result_id
    )
    SELECT 1 FROM wire
    WHERE json_array_length(cols) BETWEEN 1 AND 64 AND json_array_length(rows) = row_count
      AND json_typeof($7::json) = 'object'
      AND (SELECT count(DISTINCT col->>'name') = json_array_length(cols)
                  AND bool_and(coalesce((col->>'name') COLLATE "C" ~ '^[A-Za-z_][A-Za-z0-9_]{0,63}$'
                     AND json_typeof(col->'name') = 'string'
                     AND json_typeof(col->'type') = 'string' AND col->>'type' <> ''
                     AND (SELECT array_agg(key ORDER BY key COLLATE "C") FROM json_object_keys(col) AS key)
                         = ARRAY['name', 'type'], false))
           FROM json_array_elements(cols) AS col)
      AND (model IS NULL OR (
          (SELECT array_agg(key ORDER BY key COLLATE "C") FROM json_object_keys(model) AS key)
              = ARRAY['columns', 'duration_ms', 'result_id', 'row_count', 'rows', 'truncated']
          AND (model->'result_id')::text = to_json(result_id)::text
          AND (model->'row_count')::text = row_count::text
          AND (model->'duration_ms')::text = duration_ms::text
          AND (model->'columns')::text = cols::text
          AND json_array_length(model->'rows') BETWEEN 0 AND least(row_count, 50)
          AND (model->'truncated')::text = (json_array_length(model->'rows') < row_count)::text
      ))
      AND NOT EXISTS (
          SELECT FROM json_array_elements(rows) WITH ORDINALITY AS web(row, pos)
          LEFT JOIN json_array_elements(model->'rows') WITH ORDINALITY AS visible(row, pos) USING (pos)
          WHERE json_array_length(web.row) <> json_array_length(cols)
             OR (visible.pos IS NOT NULL AND visible.row::text <> web.row::text)
      )
    """, [query.columns_json, query.rows_json, model, "#{query.row_count}", "#{query.duration_ms}",
      query.result_id, query.query_json]), fn _ -> "result_invalid" end)?
  if List.length(rows) != 1 do return Err("result_invalid") end
  let web = "{\"columns\":" <> query.columns_json <> ",\"rows\":" <> query.rows_json
    <> ",\"row_count\":#{query.row_count},\"duration_ms\":#{query.duration_ms},\"compiled_sql\":"
    <> Json.encode_string(query.compiled_sql) <> "}"
  if bytes_in(web) > 8388608 do return Err("result_invalid") end
  Ok(ResultPayload { query_json: query.query_json, from_ns: "#{query.from_ns}", until_ns: "#{query.until_ns}",
    web_json: web, model_json: model, item_json: "", source_expires_ns: source_expiry(query.source_expires_ns)? })
end

pub fn prepare_preview_payload(conn :: borrow PgConn, draft :: PreviewDraftInput) -> ResultPayload!String do
  if bytes_in(draft.item_json) < 2 || bytes_in(draft.item_json) > 65536
    || bytes_in(draft.results_json) > 8388608 do
    return Err("result_invalid")
  end
  let rows = Result.map_err(Pg.query(conn, """
    SELECT 1 WHERE json_typeof($1::json) = 'object'
      AND NOT EXISTS (SELECT FROM json_object_keys($1::json) AS key
                      GROUP BY key HAVING key = 'id' OR count(*) > 1)
      AND json_array_length($2::json) <= 6
      AND NOT EXISTS (
          SELECT FROM json_array_elements($2::json) AS result
          WHERE NOT coalesce(json_typeof(result->'binding') = 'string'
             AND json_array_length(result->'rows') <= 5000, false)
      )
      AND (SELECT count(DISTINCT result->>'binding') = count(*)
           FROM json_array_elements($2::json) AS result)
    """, [draft.item_json, draft.results_json]), fn _ -> "result_invalid" end)?
  if List.length(rows) != 1 do return Err("result_invalid") end
  let web = "{\"results\":" <> draft.results_json <> ",\"fits_dashboard_limits\":"
    <> Json.encode_bool(draft.fits_dashboard_limits) <> "}"
  if bytes_in(web) > 8388608 do return Err("result_invalid") end
  Ok(ResultPayload { query_json: "", from_ns: "", until_ns: "", web_json: web, model_json: "",
    item_json: draft.item_json, source_expires_ns: source_expiry(draft.source_expires_ns)? })
end

fn model_column(value :: JsonValue) -> (String, Bool)!String do
  case value do
    JsonObject(fields) ->
      let name = json_string(json_field(fields, "name")?)?
      let kind = json_string(json_field(fields, "type")?)?
      let numeric = Regex.is_match(~r/\A(?:(?:Nullable|LowCardinality)\()*(?:U?Int(?:8|16|32|64|128|256)|Float(?:32|64)|Decimal(?:32|64|128|256)?\([0-9 ,]+\))\)*\z/, kind)
      Ok((name, numeric))
    _ -> Err("result_invalid")
  end
end

fn guarded_cell(raw :: JsonValue, guarded :: JsonValue, numeric :: Bool) -> Option<AnswerCell> do
  case (raw, guarded) do
    (JsonNumber(exact), JsonNumber(value)) when exact == value -> Some(NumberCell(exact))
    (JsonString(exact), JsonString(value)) when numeric && Regex.is_match(~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/, exact) ->
      if exact == value do Some(NumberCell(exact)) else None end
    (JsonString(_), JsonString(value)) -> Some(TextCell(value))
    (JsonBool(exact), JsonBool(value)) when exact == value -> Some(BooleanCell(value))
    (_, JsonNull) -> Some(NullCell)
    _ -> None
  end
end

fn grounding_row(columns :: List<(String, Bool)>, raw :: JsonValue,
  guarded :: List<JsonValue>) -> Map<String, AnswerCell>!String do
  let cells = json_array(raw)?
  if List.length(cells) != List.length(columns) || List.length(guarded) != List.length(columns) do
    return Err("result_invalid")
  end
  let entries = for ((name, numeric), (original, redacted)) in List.zip(columns, List.zip(cells, guarded)) do
    case guarded_cell(original, redacted, numeric) do
      Some(cell) -> [(name, cell)]
      None -> []
    end
  end
  Ok(Map.from_list(List.flatten(entries)))
end

## Pass the same positional rows the redaction guard allowed into the model
## request. Complex and changed numeric cells have no substitution binding.
pub fn grounding_result(model :: StoredModelResult,
  guarded_rows :: List<List<JsonValue>>) -> ExecutedAnswerResult!String do
  let raw = Result.map_err(parse_json_value(model.model_json), fn _ -> "result_invalid" end)?
  case raw do
    JsonObject(fields) ->
      let raw_columns = json_array(json_field(fields, "columns")?)?
      let columns = for col in raw_columns do model_column(col)? end
      let raw_rows = json_array(json_field(fields, "rows")?)?
      if List.length(raw_rows) > 50 || List.length(raw_rows) != List.length(guarded_rows) do
        return Err("result_invalid")
      end
      let rows = for (original, redacted) in List.zip(raw_rows, guarded_rows) do
        grounding_row(columns, original, redacted)?
      end
      Ok(ExecutedAnswerResult { thread_id: model.thread_id, result_id: model.result_id, rows: rows })
    _ -> Err("result_invalid")
  end
end
