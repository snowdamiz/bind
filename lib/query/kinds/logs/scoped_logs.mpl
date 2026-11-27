from EventVisibility import EventDeletionJournal
from Logs import (
  ClickHouseLogReader,
  LogComparison,
  LogCursor,
  LogDimension,
  LogFilter,
  LogQueryError,
  LogRow,
  LogsPage,
  LogsQuery,
  scoped_log_request
)
from QueryRelation import (
  QueryParameter, QueryWindow, RelationSource, ScopedRelation, compile_chat_log_relation, compile_relation
)

pub type ScopedLogOrder do
  History
  Append(Option<U64>)
end

pub struct CompiledLogs do
  project_id :: Int
  sql :: String
  parameters :: List<QueryParameter>
end

struct LogPredicate do
  sql :: String
  parameters :: List<QueryParameter>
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

fn bind(name :: String, value :: String) -> QueryParameter do
  QueryParameter { name: "param_#{name}", value: value }
end

fn render_in(column :: String, expression, name :: String, values :: List<String>) -> LogPredicate do
  let indexed = List.enumerate(values)
  let parameters = for entry in indexed do
    let (index, value) = entry
    bind("#{name}_#{index}", value)
  end
  let terms = for entry in indexed do
    let (index, _) = entry
    expression("#{name}_#{index}")
  end
  LogPredicate { sql: "#{column} IN (#{String.join(terms, ", ")})", parameters: parameters }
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
  parameter :: QueryParameter) -> LogPredicate do
  LogPredicate {
    sql: "#{column} #{comparison_operator(comparison)} #{expression}",
    parameters: [parameter]
  }
end

fn compile_filter(entry :: (Int, LogFilter)) -> LogPredicate!String do
  let (index, filter) = entry
  let name = "filter#{index}"
  case filter do
    LogFilter.TextCompare(dimension, comparison, value) ->
      let parameter = bind(name, text_parameter(value)?)
      Ok(compare(dimension_column(dimension), comparison, text_expression(name), parameter))
    LogFilter.TextContains(dimension, value) ->
      let column = dimension_column(dimension)
      let term = text_expression(name)
      Ok(LogPredicate {
        sql: "position(#{column}, #{term}) > 0",
        parameters: [bind(name, text_parameter(value)?)]
      })
    LogFilter.TextExists(dimension) ->
      Ok(LogPredicate { sql: "isNotNull(#{dimension_column(dimension)})", parameters: [] })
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
      Ok(LogPredicate { sql: "isNotNull(severity)", parameters: [] })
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
      Ok(LogPredicate { sql: "template_id != 0", parameters: [] })
  end
end

fn compile_text(text :: Option<String>) -> List<LogPredicate>!String do
  case text do
    None -> Ok([])
    Some(value) ->
      let term = "lower(#{text_expression("search")})"
      let parameter = bind("search", text_parameter(value)?)
      Ok([
        LogPredicate {
          sql: "notEmpty(tokens(#{term}, 'splitByNonAlpha')) AND hasAllTokens(lower(body), #{term})",
          parameters: [parameter]
        }
      ])
  end
end

fn compile_cursor(query :: LogsQuery) -> List<LogPredicate>!String do
  case query.page_after do
    None -> Ok([])
    Some(cursor) ->
      if cursor.ts_ns < query.from_ns || cursor.ts_ns >= query.until_ns do
        return Err("log cursor is outside the time range")
      end
      Ok([
        LogPredicate {
          sql: "(ts, rec_seq) < (fromUnixTimestamp64Nano({cursor_ns:Int64}), {cursor_seq:UInt64})",
          parameters: [
            bind("cursor_ns", "#{cursor.ts_ns}"),
            bind("cursor_seq", U64.to_string(cursor.rec_seq))
          ]
        }
      ])
  end
end

fn read_position(query :: LogsQuery, order :: ScopedLogOrder) -> List<LogPredicate>!String do
  case order do
    ScopedLogOrder.History -> compile_cursor(query)
    ScopedLogOrder.Append(None) -> Ok([])
    ScopedLogOrder.Append(Some(seq)) -> Ok([
      LogPredicate { sql: "rec_seq > {append_after:UInt64}", parameters: [bind("append_after", U64.to_string(seq))] }
    ])
  end
end

## The caller supplies the authorized project and its current deletion decision.
pub fn compile_logs(project :: Int,
  journal :: EventDeletionJournal,
  query :: LogsQuery,
  order :: ScopedLogOrder) -> CompiledLogs!String do
  let window = QueryWindow { from_ns: query.from_ns, until_ns: query.until_ns }
  let relation = compile_relation(project, window, RelationSource.LogRows, journal, [])?
  render_logs(relation, query, order, "")
end

pub fn compile_chat_logs(project :: Int,
  journal :: EventDeletionJournal,
  query :: LogsQuery,
  retention_days :: Int) -> CompiledLogs!String do
  let window = QueryWindow { from_ns: query.from_ns, until_ns: query.until_ns }
  let relation = compile_chat_log_relation(project, window, journal, retention_days)?
  render_logs(relation, query, ScopedLogOrder.History, ", toString(source_expires_s) AS expires_s")
end

fn render_logs(relation :: ScopedRelation,
  query :: LogsQuery,
  order :: ScopedLogOrder,
  private_columns :: String) -> CompiledLogs!String do
  if query.limit < 1 || query.limit > 200 do
    return Err("log page limit must be between 1 and 200")
  end
  if List.length(query.filters) > 16 do
    return Err("log query supports up to 16 filters")
  end
  let filters = for entry in List.enumerate(query.filters) do
    compile_filter(entry)?
  end
  let predicates = filters ++ compile_text(query.text)? ++ read_position(query, order)?
  let parameters = relation.parameters ++ [bind("page_size", "#{query.limit + 1}")]
    ++ List.flat_map(predicates, fn predicate -> predicate.parameters end)
  let parameter_bytes = List.reduce(parameters,
    0,
    fn size, parameter -> size
      + String.length(parameter.name)
      + String.length(parameter.value)
      + 2 end)
  if parameter_bytes > 6000 do
    return Err("log filters exceed the HTTP parameter budget")
  end
  let where_clause = if List.length(predicates) == 0 do
    ""
  else
    let terms = List.map(predicates, fn predicate -> predicate.sql end)
    "WHERE #{String.join(terms, " AND ")}\n"
  end
  let ordering = case order do
    ScopedLogOrder.History -> "ts DESC, rec_seq DESC"
    ScopedLogOrder.Append(_) -> "rec_seq ASC"
  end
  let sql = """
SELECT toString(toUnixTimestamp64Nano(ts)) AS ts_ns, toString(rec_seq) AS seq,
       env, service, release, severity, toString(template_id) AS template,
       toString(event_id) AS event, body#{private_columns}
FROM (
#{relation.sql}
) AS scoped_logs
#{where_clause}ORDER BY #{ordering}
LIMIT {page_size:UInt64}
FORMAT JSON
"""
  Ok(CompiledLogs { project_id: relation.project_id, sql: sql, parameters: parameters })
end

fn request_for(reader :: ClickHouseLogReader,
  compiled :: CompiledLogs,
  order :: ScopedLogOrder) -> Int!String do
  if String.contains(reader.endpoint, "?") || String.contains(reader.endpoint, "#") do
    return Err("ClickHouse endpoint must have no query string or fragment")
  end
  let timeout = case order do
    ScopedLogOrder.History -> 12000
    ScopedLogOrder.Append(_) -> 3000
  end
  let request = scoped_log_request(reader, compiled.project_id, timeout, 8_388_608)
    |> Http.body(compiled.sql)
  Ok(List.reduce(compiled.parameters,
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

fn decode_log_page(body :: String, limit :: Int) -> (LogsPage, Json)!String do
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
  Ok((LogsPage { rows: rows, next_cursor: next_cursor }, data))
end

pub fn decode_scoped_logs_page(body :: String, limit :: Int) -> LogsPage!String do
  let (page, _) = decode_log_page(body, limit)?
  Ok(page)
end

pub fn decode_chat_log_expiry(value :: Json) -> Int!String do
  let seconds = Option.ok_or(String.to_int(Json.as_string(value)?), "invalid log source expiry")?
  if seconds < 1 || seconds > 4_294_967_295 do
    return Err("invalid log source expiry")
  end
  Ok(seconds * 1_000_000_000)
end

pub fn decode_chat_logs_page(body :: String, limit :: Int) -> (LogsPage, Option<Int>)!String do
  let (page, data) = decode_log_page(body, limit)?
  # The extra row detects truncation. Only the returned page carries log data.
  let expiries = for index in 0..List.length(page.rows) do
    decode_chat_log_expiry(Json.object_get(Json.array_get(data, index)?, "expires_s")?)?
  end
  let earliest = List.reduce(expiries, None, fn(current, expiry) ->
    Some(Math.min(Option.unwrap_or(current, expiry), expiry))
  end)
  Ok((page, earliest))
end

fn fetch_logs(request :: Int, limit :: Int) -> LogsPage!String do
  case Http.send(request) do
    Ok(response) ->
      if response.status == 200 do
        case decode_scoped_logs_page(response.body, limit) do
          Ok(page)
          Err(_) -> Err("invalid ClickHouse log response")
        end
      else
        Err("ClickHouse log read failed: HTTP #{response.status}")
      end
    Err(_) -> Err("ClickHouse log transport failed")
  end
end

fn read_in_order(reader :: ClickHouseLogReader,
  project :: Int,
  journal :: EventDeletionJournal,
  query :: LogsQuery,
  order :: ScopedLogOrder) -> Result<(LogsPage, String), LogQueryError> do
  let compiled = Result.map_err(compile_logs(project, journal, query, order),
    fn error -> LogQueryError.InvalidLogQuery(error) end)?
  let request = Result.map_err(request_for(reader, compiled, order),
    fn error -> LogQueryError.InvalidLogQuery(error) end)?
  let page = Result.map_err(fetch_logs(request, query.limit),
    fn error -> LogQueryError.LogReadUnavailable(error) end)?
  Ok((page, compiled.sql))
end

pub fn read_scoped_logs_with_sql(reader :: ClickHouseLogReader,
  project :: Int,
  journal :: EventDeletionJournal,
  query :: LogsQuery) -> Result<(LogsPage, String), LogQueryError> do
  read_in_order(reader, project, journal, query, ScopedLogOrder.History)
end

pub fn read_scoped_logs(reader :: ClickHouseLogReader,
  project :: Int,
  journal :: EventDeletionJournal,
  query :: LogsQuery) -> Result<LogsPage, LogQueryError> do
  let (page, _) = read_scoped_logs_with_sql(reader, project, journal, query)?
  Ok(page)
end

pub fn read_scoped_logs_after(reader :: ClickHouseLogReader,
  project :: Int,
  journal :: EventDeletionJournal,
  query :: LogsQuery,
  after_seq :: Option<U64>) -> Result<List<LogRow>, LogQueryError> do
  let (page, _) = read_in_order(reader, project, journal, query, ScopedLogOrder.Append(after_seq))?
  Ok(page.rows)
end
