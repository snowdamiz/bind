from ChatReadBudget import ChatReadBudget, charge_chat_reads, fresh_chat_read_budget
from ChatToolContract import ChatToolCall, ChatToolKind, chat_argument_json
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from DeletionJournal import DeletionDecision, decode_deletion_snapshot
from EventVisibility import EventDeletionJournal
from Kinds.Logs.ScopedLogs import compile_chat_logs, decode_chat_log_expiry, decode_chat_logs_page
from Kinds.Logs.Wire import log_row_json
from Logs import ClickHouseLogReader, LogRow, LogsPage, LogsQuery, scoped_log_request
from LogsInput import decode_logs_subscription
from QueryExecution import chat_query_rows_per_read
from QueryRelation import QueryParameter, QueryWindow, compile_chat_log_relation
from QueryTime import decode_query_time
from RecordJson import JsonValue

pub type SearchLogsLease do
  NoLogContributions
  LogSourceExpiry(Int)
end

pub struct SearchLogsResult do
  model_json :: String
  web_json :: String
  lease :: SearchLogsLease
end

pub struct SearchLogsConfig do
  reader :: ClickHouseLogReader
  retention_sql :: String
end

pub fn live_search_logs_config(reader :: ClickHouseLogReader) -> SearchLogsConfig do
  SearchLogsConfig {
    reader: reader,
    retention_sql: "SELECT days FROM public.chat_logs_retention_days($1::bigint)"
  }
end

pub struct SearchLogsAttempt do
  outcome :: SearchLogsResult!String
  budget :: ChatReadBudget
end

struct SearchLogsBasis do
  deletion :: DeletionDecision
  retention_days :: Int
end

fn read_basis(pool :: PoolHandle,
  scope :: ChatToolScope,
  retention_sql :: String) -> SearchLogsBasis!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
      let authority = authorize_chat_tool_read(conn, scope)?
      let rows = Pg.query(conn,
        "SELECT epoch::text, decision, rec_seqs::text FROM public.deletion_read_snapshot($1::bigint)",
        ["#{scope.project_id}"])?
      let deletion = decode_deletion_snapshot(rows, scope.project_id)?
      let days = case Pg.query(conn, retention_sql, ["#{scope.project_id}"])? do
        [row] -> Option.ok_or(String.to_int(Map.get(row, "days")), "search_logs_unavailable")?
        _ -> return Err("search_logs_unavailable")
      end
      if deletion.epoch != authority.deletion_epoch || days < 1 || days > 65_535 do
        return Err("search_logs_unavailable")
      end
      Ok(SearchLogsBasis { deletion: deletion, retention_days: days })
    end)
end

fn closed_object(value :: JsonValue, keys :: List<String>) -> Bool do
  case value do
    JsonValue.JsonObject(fields) -> List.all(fields, fn((key, _)) -> List.contains(keys, key) end)
    _ -> false
  end
end

fn query_window(invocation :: ChatToolCall, cutoff_ns :: Int) -> QueryWindow!String do
  if !Map.has_key(invocation.arguments, "time") do
    return Ok(QueryWindow { from_ns: cutoff_ns - 86_400_000_000_000, until_ns: cutoff_ns })
  end
  if !closed_object(Map.get(invocation.arguments, "time"),
    ["range", "from", "until", "from_ns", "until_ns"]) do
    return Err("invalid_search_logs")
  end
  let time = Json.parse(chat_argument_json(invocation, "time")?)?
  let decoded = decode_query_time(time, cutoff_ns)?
  Ok(decoded.window)
end

fn compile_search(invocation :: ChatToolCall,
  cutoff_ns :: Int,
  retention_days :: Int) -> LogsQuery!String do
  let window = query_window(invocation, cutoff_ns)?
  if window.from_ns < cutoff_ns - retention_days * 86_400_000_000_000
    || window.until_ns > cutoff_ns do
    return Err("invalid_search_logs")
  end
  let filters = if Map.has_key(invocation.arguments, "filters") do
    case Map.get(invocation.arguments, "filters") do
      JsonValue.JsonArray(values) when List.all(values,
        fn value -> closed_object(value, ["field", "op", "value"]) end) -> ()
      _ -> return Err("invalid_search_logs")
    end
    chat_argument_json(invocation, "filters")?
  else
    "[]"
  end
  let text = if Map.has_key(invocation.arguments, "text") do
    ",\"text\":" <> chat_argument_json(invocation, "text")?
  else
    ""
  end
  let limit = if Map.has_key(invocation.arguments, "limit") do
    chat_argument_json(invocation, "limit")?
  else
    "200"
  end
  decode_logs_subscription("""
    {"kind":"logs","from_ns":"#{window.from_ns}","until_ns":"#{window.until_ns}",
     "filters":#{filters},"limit":#{limit}#{text}}
    """)
end

fn read_log_statement(reader :: ClickHouseLogReader,
  project :: Int,
  sql :: String,
  parameters :: List<QueryParameter>,
  deadline_ns :: Int,
  body_limit :: Int) -> (String, Int)!String do
  let timeout_ms = (deadline_ns - Monotonic.now_nanos()) / 1_000_000
  if timeout_ms < 1 do
    return Err("chat_turn_deadline")
  end
  let request = scoped_log_request(reader, project, timeout_ms, body_limit)
    |> Http.body(sql)
  let bound = List.reduce(parameters,
    request,
    fn handle, parameter -> Http.query(handle, parameter.name, parameter.value) end)
  let response = Http.send(bound)?
  if response.status != 200 do
    return Err("search_logs_unavailable")
  end
  let result = Json.parse(response.body)?
  let metrics = Json.object_get(result, "statistics")?
  let rows = Json.as_int(Json.object_get(metrics, "rows_read")?)?
  if rows < 0 || rows > chat_query_rows_per_read() do
    return Err("chat_query_budget")
  end
  Ok((response.body, rows))
end

# Engine progress can include other tenants. Return only the scoped count.
fn read_candidate_count(reader :: ClickHouseLogReader,
  project :: Int,
  journal :: EventDeletionJournal,
  query :: LogsQuery,
  retention_days :: Int,
  deadline_ns :: Int) -> (Int, Option<Int>, Int)!String do
  let window = QueryWindow { from_ns: query.from_ns, until_ns: query.until_ns }
  let relation = compile_chat_log_relation(project, window, journal, retention_days)?
  let sql = """
SELECT toString(count()) AS visible_count, toString(minOrNull(source_expires_s)) AS expires_s
FROM (
#{relation.sql}
)
FORMAT JSON
"""
  let (body, scanned) = read_log_statement(reader,
    project,
    sql,
    relation.parameters,
    deadline_ns,
    4096)?
  let data = Json.object_get(Json.parse(body)?, "data")?
  if Json.array_length(data)? != 1 do
    return Err("search_logs_unavailable")
  end
  let row = Json.array_get(data, 0)?
  let count = Json.object_get(row, "visible_count")?
  let text = Json.as_string(count)?
  let visible = Option.ok_or(String.to_int(text), "search_logs_unavailable")?
  if visible < 0 do
    return Err("search_logs_unavailable")
  end
  let expiry = Json.object_get(row, "expires_s")?
  if visible == 0 && Json.is_null(expiry) do
    return Ok((0, None, scanned))
  end
  if visible == 0 do return Err("search_logs_unavailable") end
  Ok((visible, Some(decode_chat_log_expiry(expiry)?), scanned))
end

fn clean_text(text :: String) -> String do
  Regex.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/, text, " ")
end

fn utf8_prefix(bytes :: Bytes, size :: Int) -> String do
  case Bytes.slice(bytes, 0, size) do
    Ok(prefix) ->
      case Bytes.to_utf8(prefix) do
        Ok(text) -> text
        Err(_) -> utf8_prefix(bytes, size - 1)
      end
    Err(_) -> ""
  end
end

fn model_text(text :: String) -> String do
  let bytes = Bytes.from_utf8(text)
  if Bytes.length(bytes) <= 500 do
    return text
  end
  utf8_prefix(bytes, 500)
end

fn model_row(row :: LogRow) -> String do
  """
  {"ts_ns":"#{row.cursor.ts_ns}","severity":#{row.severity},
   "service":#{Json.encode_string(model_text(row.service_name))},
   "template_id":"#{U64.to_string(row.template_id)}","event_id":"#{U64.to_string(row.event_id)}",
   "body":#{Json.encode_string(model_text(clean_text(row.body)))}}
  """
end

fn result_json(rows :: List<String>, truncated :: Bool, count :: Option<Int>) -> String do
  let scanned = case count do
    Some(value) -> ",\"count_scanned\":#{value}"
    None -> ""
  end
  let total = List.length(rows)
  "{\"rows\":[#{String.join(rows,
    ",")}],\"row_count\":#{total},\"truncated\":#{Json.encode_bool(truncated)}#{scanned}}"
end

fn format_result(page :: LogsPage, count :: Option<Int>, lease :: SearchLogsLease) -> SearchLogsResult do
  let rows = for row in page.rows do
    %{row |
      env: clean_text(row.env),
      service_name: clean_text(row.service_name),
      release: clean_text(row.release)
    }
  end
  let more = Option.is_some(page.next_cursor)
  SearchLogsResult {
    model_json: result_json(List.map(List.take(rows, 20), model_row),
      more || List.length(rows) > 20,
      count),
    web_json: result_json(List.map(rows, log_row_json), more, count),
    lease: lease
  }
end

fn rejected(budget :: ChatReadBudget, code :: String) -> SearchLogsAttempt do
  SearchLogsAttempt { outcome: Err(code), budget: budget }
end

fn prepare_search(pool :: PoolHandle,
  config :: SearchLogsConfig,
  scope :: ChatToolScope,
  invocation :: ChatToolCall) -> (SearchLogsBasis, LogsQuery)!String do
  case invocation.tool do
    ChatToolKind.SearchLogs -> ()
    _ -> return Err("invalid_search_logs")
  end
  if config.reader.user != "bind_chat"
    || String.contains(config.reader.endpoint, "?")
    || String.contains(config.reader.endpoint, "#") do
    return Err("search_logs_unavailable")
  end
  let basis = Result.map_err(read_basis(pool, scope, config.retention_sql),
    fn reason -> if reason == "chat_scope_denied" do
      reason
    else
      "search_logs_unavailable"
    end end)?
  let query = Result.map_err(compile_search(invocation, scope.cutoff_ns, basis.retention_days),
    fn _ -> "invalid_search_logs" end)?
  Ok((basis, query))
end

## Pass model_json through the chat redaction guard. Engine scan metrics stay
## in the turn budget and are never included in either result surface.
pub fn search_logs_before(pool :: PoolHandle,
  config :: SearchLogsConfig,
  scope :: ChatToolScope,
  invocation :: ChatToolCall,
  budget :: ChatReadBudget) -> SearchLogsAttempt do
  let max_rows = chat_query_rows_per_read()
  let deadline = Math.min(budget.deadline_ns, Monotonic.now_nanos() + 12_000_000_000)
  let charged = case charge_chat_reads(budget, 1, max_rows) do
    Ok(charged) -> charged
    Err(code) -> return rejected(budget, code)
  end
  let (basis, query) = case prepare_search(pool, config, scope, invocation) do
    Ok(prepared) -> prepared
    Err(code) -> return rejected(budget, code)
  end
  let journal = basis.deletion.journal
  let compiled = case compile_chat_logs(scope.project_id, journal, query, basis.retention_days) do
    Ok(compiled) -> compiled
    Err(_) -> return rejected(budget, "invalid_search_logs")
  end
  let (body, scanned) = case read_log_statement(config.reader,
    scope.project_id,
    compiled.sql,
    compiled.parameters,
    deadline,
    8_388_608) do
    Ok(read) -> read
    Err(_) -> return rejected(charged, "search_logs_unavailable")
  end
  let remaining = %{charged | rows_left: charged.rows_left + max_rows - scanned}
  let (page, page_expiry) = case decode_chat_logs_page(body, query.limit) do
    Ok(decoded) -> decoded
    Err(_) -> return rejected(remaining, "search_logs_unavailable")
  end
  let (count, expiry, available) = if List.length(page.rows) == 0 do
    let counted = case charge_chat_reads(remaining, 1, max_rows) do
      Ok(counted) -> counted
      Err(code) -> return rejected(remaining, code)
    end
    case read_candidate_count(config.reader, scope.project_id, journal, query, basis.retention_days, deadline) do
      Ok((visible, earliest, scanned)) -> (Some(visible), earliest,
        %{counted | rows_left: counted.rows_left + max_rows - scanned})
      Err(_) -> return rejected(counted, "search_logs_unavailable")
    end
  else
    (None, page_expiry, remaining)
  end
  let current = case read_basis(pool, scope, config.retention_sql) do
    Ok(current) -> current
    Err(_) -> return rejected(available, "search_logs_scope_changed")
  end
  if current.deletion.epoch != basis.deletion.epoch
    || current.retention_days != basis.retention_days do
    return rejected(available, "search_logs_scope_changed")
  end
  if Monotonic.now_nanos() >= deadline do
    return rejected(available, "chat_turn_deadline")
  end
  let now_ns = DateTime.to_unix_secs(DateTime.utc_now()) * 1_000_000_000
  let lease = case expiry do
    None -> SearchLogsLease.NoLogContributions
    Some(ns) when ns > now_ns -> SearchLogsLease.LogSourceExpiry(ns)
    Some(_) -> return rejected(available, "search_logs_unavailable")
  end
  SearchLogsAttempt { outcome: Ok(format_result(page, count, lease)), budget: available }
end

## Server configuration supplies the bind_chat reader and fixed retention SQL.
## The SQL takes the authorized project as $1 and returns one row with days.
pub fn search_logs(pool :: PoolHandle,
  config :: SearchLogsConfig,
  scope :: ChatToolScope,
  invocation :: ChatToolCall) -> SearchLogsResult!String do
  let budget = fresh_chat_read_budget(Monotonic.now_nanos() + 12_000_000_000)
  let attempt = search_logs_before(pool, config, scope, invocation, budget)
  attempt.outcome
end
