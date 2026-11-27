from ChatToolContract import ChatToolCall, ChatToolKind, chat_argument_json
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from DeletionJournal import DeletionDecision, decode_deletion_snapshot
from EventVisibility import EventDeletionJournal
from Kinds.Logs.ScopedLogs import read_scoped_logs
from Kinds.Logs.Wire import log_row_json
from Logs import ClickHouseLogReader, LogQueryError, LogRow, LogsPage, LogsQuery, scoped_log_request
from LogsInput import decode_logs_subscription
from QueryRelation import QueryWindow, RelationSource, compile_relation
from QueryTime import decode_query_time
from RecordJson import JsonValue

pub struct SearchLogsResult do
  model_json :: String
  web_json :: String
end

pub struct SearchLogsConfig do
  reader :: ClickHouseLogReader
  retention_sql :: String
end

struct SearchLogsBasis do
  deletion :: DeletionDecision
  retention_days :: Int
end

fn read_basis(pool :: PoolHandle,
  scope :: ChatToolScope,
  retention_sql :: String) -> SearchLogsBasis!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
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
  if !closed_object(Map.get(invocation.arguments, "time"), ["range", "from", "until", "from_ns", "until_ns"]) do
    return Err("invalid_search_logs")
  end
  let time = Json.parse(chat_argument_json(invocation, "time")?)?
  let decoded = decode_query_time(time, cutoff_ns)?
  Ok(decoded.window)
end

fn compile_search(invocation :: ChatToolCall, cutoff_ns :: Int, retention_days :: Int) -> LogsQuery!String do
  let window = query_window(invocation, cutoff_ns)?
  if window.from_ns < cutoff_ns - retention_days * 86_400_000_000_000 || window.until_ns > cutoff_ns do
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

# Engine progress includes rows outside the tenant. Count only visible candidates.
fn count_candidates(reader :: ClickHouseLogReader, project :: Int, journal :: EventDeletionJournal,
  query :: LogsQuery, deadline_ns :: Int) -> Int!String do
  let window = QueryWindow { from_ns: query.from_ns, until_ns: query.until_ns }
  let relation = compile_relation(project, window, RelationSource.LogRows, journal, [])?
  let timeout_ms = (deadline_ns - Monotonic.now_nanos()) / 1_000_000
  if timeout_ms < 1 do
    return Err("search_logs_unavailable")
  end
  let request = scoped_log_request(reader, project, timeout_ms, 1024)
    |> Http.body("SELECT count() FROM (\n#{relation.sql}\n) FORMAT TabSeparated")
  let bound = List.reduce(relation.parameters, request,
    fn handle, parameter -> Http.query(handle, parameter.name, parameter.value) end)
  let response = Http.send(bound)?
  if response.status != 200 do
    return Err("search_logs_unavailable")
  end
  case String.to_int(String.trim(response.body)) do
    Some(count) when count >= 0 -> Ok(count)
    _ -> Err("search_logs_unavailable")
  end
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
  "{\"rows\":[#{String.join(rows, ",")}],\"row_count\":#{total},\"truncated\":#{Json.encode_bool(truncated)}#{scanned}}"
end

fn format_result(page :: LogsPage, count :: Option<Int>) -> SearchLogsResult do
  let rows = for row in page.rows do
    %{row | env: clean_text(row.env), service_name: clean_text(row.service_name), release: clean_text(row.release)}
  end
  let more = Option.is_some(page.next_cursor)
  SearchLogsResult {
    model_json: result_json(List.map(List.take(rows, 20), model_row), more || List.length(rows) > 20, count),
    web_json: result_json(List.map(rows, log_row_json), more, count)
  }
end

## Server configuration supplies the bind_chat reader and fixed retention SQL.
## The SQL takes the authorized project as $1 and returns one row with days.
## Pass model_json through the chat redaction guard before any model call.
pub fn search_logs(pool :: PoolHandle, config :: SearchLogsConfig, scope :: ChatToolScope,
  invocation :: ChatToolCall) -> SearchLogsResult!String do
  case invocation.tool do
    ChatToolKind.SearchLogs -> ()
    _ -> return Err("invalid_search_logs")
  end
  let reader = config.reader
  if reader.user != "bind_chat" do
    return Err("search_logs_unavailable")
  end
  let basis = Result.map_err(read_basis(pool, scope, config.retention_sql), fn reason ->
    if reason == "chat_scope_denied" do reason else "search_logs_unavailable" end
  end)?
  let query = Result.map_err(compile_search(invocation, scope.cutoff_ns, basis.retention_days),
    fn _ -> "invalid_search_logs" end)?
  let deadline = Monotonic.now_nanos() + 12_000_000_000
  let journal = basis.deletion.journal
  let page = case read_scoped_logs(reader, scope.project_id, journal, query) do
    Ok(page) -> page
    Err(LogQueryError.InvalidLogQuery(_)) -> return Err("invalid_search_logs")
    Err(LogQueryError.LogReadUnavailable(_)) -> return Err("search_logs_unavailable")
  end
  let count = if List.length(page.rows) == 0 do
    let scanned = Result.map_err(count_candidates(reader, scope.project_id, journal, query, deadline),
      fn _ -> "search_logs_unavailable" end)?
    Some(scanned)
  else
    None
  end
  let result = format_result(page, count)
  let current = Result.map_err(read_basis(pool, scope, config.retention_sql),
    fn _ -> "search_logs_scope_changed" end)?
  if current.deletion.epoch != basis.deletion.epoch || current.retention_days != basis.retention_days do
    return Err("search_logs_scope_changed")
  end
  Ok(result)
end
