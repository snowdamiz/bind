pub type LogDimension do
  Env
  Service
  Release
end

pub type LogComparison do
  Eq
  Ne
  Gt
  Gte
  Lt
  Lte
end

pub type LogFilter do
  TextCompare(LogDimension, LogComparison, String)
  TextIn(LogDimension, List<String>)
  TextContains(LogDimension, String)
  TextExists(LogDimension)
  SeverityCompare(LogComparison, Int)
  SeverityIn(List<Int>)
  SeverityExists
  TemplateCompare(LogComparison, U64)
  TemplateIn(List<U64>)
  TemplateExists
end

pub struct LogCursor do
  ts_ns :: Int
  rec_seq :: U64
end

# Callers resolve relative time ranges to absolute Unix nanoseconds before paging.
pub struct LogsQuery do
  from_ns :: Int
  until_ns :: Int
  filters :: List<LogFilter>
  text :: Option<String>
  limit :: Int
  page_after :: Option<LogCursor>
end

pub struct LogRow do
  cursor :: LogCursor
  env :: String
  service_name :: String
  release :: String
  severity :: Int
  template_id :: U64
  event_id :: U64
  body :: String
end

pub struct LogsPage do
  rows :: List<LogRow>
  next_cursor :: Option<LogCursor>
end

pub type LogQueryError do
  InvalidLogQuery(String)
  LogReadUnavailable(String)
end

type LogReadOrder do
  History
  Append(Option<U64>)
end

# Set from service configuration with the ClickHouse read-role login.
pub struct ClickHouseLogReader do
  endpoint :: String
  user :: String
  password :: String
end

struct BoundParameter do
  name :: String
  value :: String
end

struct Predicate do
  sql :: String
  parameters :: List<BoundParameter>
end

fn dimension_column(dimension :: LogDimension) -> String do
  case dimension do
    LogDimension.Env -> "env"
    LogDimension.Service -> "service"
    LogDimension.Release -> "release"
  end
end

fn comparison_operator(comparison :: LogComparison) -> String do
  case comparison do
    LogComparison.Eq -> "="
    LogComparison.Ne -> "!="
    LogComparison.Gt -> ">"
    LogComparison.Gte -> ">="
    LogComparison.Lt -> "<"
    LogComparison.Lte -> "<="
  end
end

fn text_parameter(value :: String) -> String!String do
  let bytes = Bytes.from_utf8(value)
  if Bytes.length(bytes) > 256 do
    return Err("log text parameter exceeds 256 bytes")
  end
  # ClickHouse parses HTTP bindings in its escaped format. Hex preserves arbitrary
  # text bytes through that parser. SQL sees the decoded constant via unhex.
  Ok(Bytes.to_hex(bytes))
end

fn severity_parameter(value :: Int) -> String!String do
  if value < 0 || value > 255 do
    return Err("log severity is outside UInt8")
  end
  Ok("#{value}")
end

fn bind(name :: String, value :: String) -> BoundParameter do
  BoundParameter { name: "param_#{name}", value: value }
end

fn render_in(column :: String, expression, name :: String, values :: List<String>) -> Predicate do
  let indexed = List.enumerate(values)
  let parameters = for entry in indexed do
    let (index, value) = entry
    bind("#{name}_#{index}", value)
  end
  let terms = for entry in indexed do
    let (index, _) = entry
    expression("#{name}_#{index}")
  end
  Predicate { sql: "#{column} IN (#{String.join(terms, ", ")})", parameters: parameters }
end

fn text_expression(name :: String) -> String do
  "unhex({#{name}:String})"
end

fn severity_expression(name :: String) -> String do
  "{#{name}:UInt8}"
end

fn template_expression(name :: String) -> String do
  "{#{name}:UInt64}"
end

fn compare(column :: String,
  comparison :: LogComparison,
  expression :: String,
  parameter :: BoundParameter) -> Predicate do
  Predicate {
    sql: "#{column} #{comparison_operator(comparison)} #{expression}",
    parameters: [parameter]
  }
end

fn compile_filter(entry :: (Int, LogFilter)) -> Predicate!String do
  let (index, filter) = entry
  let name = "filter#{index}"
  case filter do
    LogFilter.TextCompare(dimension, comparison, value) ->
      let parameter = bind(name, text_parameter(value)?)
      Ok(compare(dimension_column(dimension), comparison, text_expression(name), parameter))
    LogFilter.TextContains(dimension, value) ->
      let column = dimension_column(dimension)
      let term = text_expression(name)
      Ok(Predicate {
        sql: "position(#{column}, #{term}) > 0",
        parameters: [bind(name, text_parameter(value)?)]
      })
    LogFilter.TextExists(dimension) ->
      Ok(Predicate { sql: "isNotNull(#{dimension_column(dimension)})", parameters: [] })
    LogFilter.TextIn(dimension, values) ->
      if List.length(values) == 0 || List.length(values) > 16 do
        return Err("log IN filter requires 1 to 16 values")
      end
      let encoded = for value in values do
        text_parameter(value)?
      end
      Ok(render_in(dimension_column(dimension), text_expression, name, encoded))
    LogFilter.SeverityCompare(comparison, value) ->
      let parameter = bind(name, severity_parameter(value)?)
      Ok(compare("severity", comparison, severity_expression(name), parameter))
    LogFilter.SeverityIn(values) ->
      if List.length(values) == 0 || List.length(values) > 16 do
        return Err("log IN filter requires 1 to 16 values")
      end
      let encoded = for value in values do
        severity_parameter(value)?
      end
      Ok(render_in("severity", severity_expression, name, encoded))
    LogFilter.SeverityExists ->
      Ok(Predicate { sql: "isNotNull(severity)", parameters: [] })
    LogFilter.TemplateCompare(comparison, id) ->
      Ok(compare("template_id",
        comparison,
        template_expression(name),
        bind(name, U64.to_string(id))))
    LogFilter.TemplateIn(ids) ->
      if List.length(ids) == 0 || List.length(ids) > 16 do
        return Err("log IN filter requires 1 to 16 values")
      end
      let encoded = List.map(ids, fn id -> U64.to_string(id) end)
      Ok(render_in("template_id", template_expression, name, encoded))
    LogFilter.TemplateExists ->
      Ok(Predicate { sql: "template_id != 0", parameters: [] })
  end
end

fn compile_text(text :: Option<String>) -> List<Predicate>!String do
  case text do
    None -> Ok([])
    Some(value) ->
      let term = "lower(#{text_expression("search")})"
      let parameter = bind("search", text_parameter(value)?)
      Ok([
        Predicate {
          sql: "notEmpty(tokens(#{term}, 'splitByNonAlpha')) AND hasAllTokens(lower(body), #{term})",
          parameters: [parameter]
        }
      ])
  end
end

fn compile_cursor(query :: LogsQuery) -> List<Predicate>!String do
  case query.page_after do
    None -> Ok([])
    Some(cursor) ->
      if cursor.ts_ns < query.from_ns || cursor.ts_ns >= query.until_ns do
        return Err("log cursor is outside the time range")
      end
      Ok([
        Predicate {
          sql: "(ts, rec_seq) < (fromUnixTimestamp64Nano({cursor_ns:Int64}), {cursor_seq:UInt64})",
          parameters: [
            bind("cursor_ns", "#{cursor.ts_ns}"),
            bind("cursor_seq", U64.to_string(cursor.rec_seq))
          ]
        }
      ])
  end
end

fn read_position(query :: LogsQuery, order :: LogReadOrder) -> List<Predicate>!String do
  case order do
    LogReadOrder.History -> compile_cursor(query)
    LogReadOrder.Append(None) -> Ok([])
    LogReadOrder.Append(Some(seq)) -> Ok([
      Predicate { sql: "rec_seq > {append_after:UInt64}", parameters: [bind("append_after", U64.to_string(seq))] }
    ])
  end
end

pub fn scoped_log_request(reader :: ClickHouseLogReader,
  project :: Int,
  timeout :: Int,
  max_response_bytes :: Int) -> Int do
  Http.build(:post, reader.endpoint)
    |> Http.header("X-ClickHouse-User", reader.user)
    |> Http.header("X-ClickHouse-Key", reader.password)
    |> Http.query("SQL_bind_project", "#{project}")
    |> Http.query("readonly", "1")
    |> Http.query("quota_key", "#{project}")
    |> Http.query("wait_end_of_query", "1")
    |> Http.timeout(timeout)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(max_response_bytes)
end

fn request_for(reader :: ClickHouseLogReader,
  project :: Int,
  query :: LogsQuery,
  order :: LogReadOrder) -> Int!String do
  if project < 1 || project > 4294967295 do
    return Err("authenticated project must be a positive UInt32")
  end
  if query.from_ns >= query.until_ns do
    return Err("log query requires a nonempty time range")
  end
  if query.limit < 1 || query.limit > 200 do
    return Err("log page limit must be between 1 and 200")
  end
  if List.length(query.filters) > 16 do
    return Err("log query supports up to 16 filters")
  end
  if String.contains(reader.endpoint, "?") || String.contains(reader.endpoint, "#") do
    return Err("ClickHouse endpoint must have no query string or fragment")
  end
  let filters = for entry in List.enumerate(query.filters) do
    compile_filter(entry)?
  end
  let extra = filters ++ compile_text(query.text)? ++ read_position(query, order)?
  let parameters = [
    bind("project", "#{project}"),
    bind("from_ns", "#{query.from_ns}"),
    bind("until_ns", "#{query.until_ns}"),
    bind("page_size", "#{query.limit + 1}")
  ]
    ++ List.flat_map(extra, fn predicate -> predicate.parameters end)
  let parameter_bytes = List.reduce(parameters,
    0,
    fn size, parameter -> size
      + String.length(parameter.name)
      + String.length(parameter.value)
      + 2 end)
  if parameter_bytes > 6000 do
    return Err("log filters exceed the HTTP parameter budget")
  end
  let predicates = [
    "project_id = {project:UInt32}",
    "ts >= fromUnixTimestamp64Nano({from_ns:Int64})",
    "ts < fromUnixTimestamp64Nano({until_ns:Int64})"
  ]
    ++ List.map(extra, fn predicate -> predicate.sql end)
  let where_clause = String.join(predicates, " AND ")
  let (ordering, timeout) = case order do
    LogReadOrder.History -> ("ts DESC, rec_seq DESC", 12000)
    LogReadOrder.Append(_) -> ("rec_seq ASC", 3000)
  end
  let sql = """
SELECT toString(toUnixTimestamp64Nano(ts)) AS ts_ns, toString(rec_seq) AS seq,
       env, service, release, severity, toString(template_id) AS template,
       toString(event_id) AS event, body
FROM bind.logs
WHERE #{where_clause}
ORDER BY #{ordering}
LIMIT {page_size:UInt64}
FORMAT JSON
"""
  let request = scoped_log_request(reader, project, timeout, 8_388_608) |> Http.body(sql)
  Ok(List.reduce(parameters,
    request,
    fn handle, parameter -> Http.query(handle, parameter.name, parameter.value) end))
end

fn decode_row(row :: Json) -> LogRow!String do
  let ts = Json.as_string(Json.object_get(row, "ts_ns")?)?
  let ts_ns = case String.to_int(ts) do
    Some(value) -> value
    None -> return Err("invalid log timestamp")
  end
  let rec_seq = U64.parse(Json.as_string(Json.object_get(row, "seq")?)?)?
  Ok(LogRow {
    cursor: LogCursor { ts_ns: ts_ns, rec_seq: rec_seq },
    env: Json.as_string(Json.object_get(row, "env")?)?,
    service_name: Json.as_string(Json.object_get(row, "service")?)?,
    release: Json.as_string(Json.object_get(row, "release")?)?,
    severity: Json.as_int(Json.object_get(row, "severity")?)?,
    template_id: U64.parse(Json.as_string(Json.object_get(row, "template")?)?)?,
    event_id: U64.parse(Json.as_string(Json.object_get(row, "event")?)?)?,
    body: Json.as_string(Json.object_get(row, "body")?)?
  })
end

fn decode_page(body :: String, limit :: Int) -> LogsPage!String do
  let result = Json.parse(body)?
  let data = Json.object_get(result, "data")?
  let count = Json.as_int(Json.object_get(result, "rows")?)?
  if count != Json.array_length(data)? || count > limit + 1 do
    return Err("unexpected ClickHouse result count")
  end
  let returned = if count > limit do
    limit
  else
    count
  end
  let rows = for index in 0..returned do
    decode_row(Json.array_get(data, index)?)?
  end
  let next_cursor = if count > limit do
    let last = List.last(rows)
    Some(last.cursor)
  else
    None
  end
  Ok(LogsPage { rows: rows, next_cursor: next_cursor })
end

fn fetch_logs(request :: Int, limit :: Int) -> LogsPage!String do
  case Http.send(request) do
    Ok(response) ->
      if response.status == 200 do
        case decode_page(response.body, limit) do
          Ok(page)
          Err(_) -> Err("invalid ClickHouse log response")
        end
      else
        Err("ClickHouse log read failed: HTTP #{response.status}")
      end
    Err(_) -> Err("ClickHouse log transport failed")
  end
end

# authenticated_project_id comes from the caller's authorization check.
pub fn read_logs(reader :: ClickHouseLogReader,
  authenticated_project_id :: Int,
  query :: LogsQuery) -> Result<LogsPage, LogQueryError> do
  read_logs_in_order(reader, authenticated_project_id, query, LogReadOrder.History)
end

fn read_logs_in_order(reader :: ClickHouseLogReader,
  authenticated_project_id :: Int,
  query :: LogsQuery,
  order :: LogReadOrder) -> Result<LogsPage, LogQueryError> do
  let request = case request_for(reader, authenticated_project_id, query, order) do
    Ok(value) -> value
    Err(error) -> return Err(LogQueryError.InvalidLogQuery(error))
  end
  Result.map_err(fetch_logs(request, query.limit),
    fn error -> LogQueryError.LogReadUnavailable(error) end)
end

pub fn read_logs_after(reader :: ClickHouseLogReader,
  project :: Int,
  query :: LogsQuery,
  after_seq :: Option<U64>) -> Result<List<LogRow>, LogQueryError> do
  Result.map(read_logs_in_order(reader, project, query, LogReadOrder.Append(after_seq)), fn page -> page.rows end)
end

pub fn query_logs(reader :: ClickHouseLogReader,
  authenticated_project_id :: Int,
  query :: LogsQuery) -> LogsPage!String do
  let request = request_for(reader, authenticated_project_id, query, LogReadOrder.History)?
  fetch_logs(request, query.limit)
end
