from RecordJson import JsonValue, encode_json_value, parse_json_value

pub struct RunQueryColumn do
  name :: String
  type_name :: String
end

pub struct RunQueryWeb do
  result_id :: String
  columns :: List<RunQueryColumn>
  # Each cell is an encoded JSON value with the engine's original number tokens.
  rows :: List<List<String>>
  row_count :: Int
  duration_ms :: Int
  compiled_sql :: String
end

pub struct RunQueryModel do
  result_id :: String
  columns :: List<RunQueryColumn>
  rows :: List<List<String>>
  row_count :: Int
  truncated :: Bool
  duration_ms :: Int
end

pub struct RunQueryOutput do
  web :: RunQueryWeb
  model :: Option<RunQueryModel>
  registry_epoch :: Int
  deletion_epoch :: Int
  from_ns :: Int
  until_ns :: Int
  unused_scan_rows :: Int
end

fn row_json(row :: List<String>) -> String do
  "[" <> String.join(row, ",") <> "]"
end

pub fn run_query_columns_json(columns :: List<RunQueryColumn>) -> String do
  let encoded = List.map(columns,
    fn column -> "{\"name\":"
      <> Json.encode_string(column.name)
      <> ",\"type\":"
      <> Json.encode_string(column.type_name)
      <> "}" end)
  "[" <> String.join(encoded, ",") <> "]"
end

pub fn run_query_rows_json(rows :: List<List<String>>) -> String do
  "[" <> String.join(List.map(rows, row_json), ",") <> "]"
end

pub fn run_query_model_json(model :: RunQueryModel) -> String do
  let columns = run_query_columns_json(model.columns)
  let rows = run_query_rows_json(model.rows)
  let header = Json.encode(json {
    result_id: model.result_id,
    row_count: model.row_count,
    truncated: model.truncated,
    duration_ms: model.duration_ms
  })
  String.slice(header, 0, String.length(header) - 1)
    <> ",\"columns\":"
    <> columns
    <> ",\"rows\":"
    <> rows
    <> "}"
end

fn byte_size(value :: String) -> Int = Bytes.length(Bytes.from_utf8(value))

fn reference_names(raw :: List<String>, aliases :: Map<String, String>) -> List<String> do
  let names = for name in raw do
    if Map.has_key(aliases, name) do
      Map.get(aliases, name)
    else
      name
    end
  end
  let counts = List.reduce(names,
    Map.new(),
    fn(counts, name) do
      let previous = if Map.has_key(counts, name) do
        Map.get(counts, name)
      else
        0
      end
      Map.put(counts, name, previous + 1)
    end)
  for (index, name) in List.enumerate(names) do
    if Regex.is_match(~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/, name)
      && !String.starts_with(name, "column_")
      && !List.contains(["read_rows", "rows_read", "compiled_sql"], String.to_lower(name))
      && Map.get(counts, name) == 1 do
      name
    else
      "column_#{index + 1}"
    end
  end
end

fn bounded_model(web :: RunQueryWeb) -> Option<RunQueryModel> do
  let empty = RunQueryModel {
    result_id: web.result_id,
    columns: web.columns,
    rows: [],
    row_count: web.row_count,
    truncated: web.row_count > 0,
    duration_ms: web.duration_ms
  }
  let limit = 2_000
  let envelope_bytes = byte_size(run_query_model_json(empty))
  if envelope_bytes > limit do
    return None
  end
  let (rows, _, _) = List.reduce(List.take(web.rows, 50),
    ([], envelope_bytes, true),
    fn(state, row) do
      let (accepted, size, accepting) = state
      if !accepting do
        (accepted, size, false)
      else # Include the comma and keep one byte for true changing to false.
        let addition = byte_size(row_json(row)) + 1
        if size + addition + 1 <= limit do
          ([row] ++ accepted, size + addition, true)
        else
          (accepted, size, false)
        end
      end
    end)
  let model = %{empty | rows: List.reverse(rows), truncated: List.length(rows) < web.row_count}
  Some(model)
end

fn object(value :: JsonValue) -> Map<String, JsonValue>!String do
  case value do
    JsonObject(fields) ->
      let members = Map.from_list(fields)
      if Map.size(members) != List.length(fields) do return Err("ambiguous query response fields") end
      Ok(members)
    _ -> Err("expected a query response object")
  end
end

fn required_field(fields :: Map<String, JsonValue>, name :: String) -> JsonValue!String do
  if !Map.has_key(fields, name) do return Err("missing query response field") end
  Ok(Map.get(fields, name))
end

pub fn project_run_query(body :: String,
  row_count :: Int,
  duration_ms :: Int,
  result_id :: String,
  sql :: String,
  aliases :: Map<String, String>) -> (RunQueryWeb, Option<RunQueryModel>)!String do
  let response = object(parse_json_value(body)?)?
  let meta = case required_field(response, "meta")? do
    JsonArray(entries) -> entries
    _ -> return Err("invalid query response metadata")
  end
  let width = List.length(meta)
  if width < 1 || width > 64 || row_count < 0 || row_count > 5000 do
    return Err("invalid query response dimensions")
  end
  let raw = for column in meta do
    let entry = object(column)?
    case (required_field(entry, "name")?, required_field(entry, "type")?) do
      (JsonString(name), JsonString(type_name)) -> (name, type_name)
      _ -> return Err("invalid query response column")
    end
  end
  let keys = List.map(raw, fn((name, _)) -> name end)
  if Set.size(Set.from_list(keys)) != width do
    return Err("query response has ambiguous column names")
  end
  let names = reference_names(keys, aliases)
  let columns = for (name, (_, type_name)) in List.zip(names, raw) do
    RunQueryColumn { name: name, type_name: type_name }
  end
  let data = case required_field(response, "data")? do
    JsonArray(entries) -> entries
    _ -> return Err("invalid query response data")
  end
  if List.length(data) != row_count do
    return Err("invalid query row count")
  end
  let rows = for entry in data do
    let row = object(entry)?
    let cells = for name in keys do
      encode_json_value(required_field(row, name)?)?
    end
    cells
  end
  let web = RunQueryWeb {
    result_id: result_id,
    columns: columns,
    rows: rows,
    row_count: row_count,
    duration_ms: duration_ms,
    compiled_sql: sql
  }
  Ok((web, bounded_model(web)))
end
