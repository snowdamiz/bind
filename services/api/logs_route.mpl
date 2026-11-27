from BrowserHttp import browser_error, browser_post_rejection, browser_response
from DeletionJournal import read_project_deletions
from Kinds.Logs.ScopedLogs import read_scoped_logs_with_sql
from Logs import ClickHouseLogReader, LogCursor, LogQueryError, LogRow, LogsPage
from LogsAccess import authorize_logs, logs_project_id
from LogsInput import decode_logs_query
from QueryInspection import query_inspection
from Session import read_session_cookie

pub fn logs_reader_from_environment() -> Option<ClickHouseLogReader>!String do
  let endpoint = Env.get("BIND_LOGS_CLICKHOUSE_URL", Env.get("BIND_CLICKHOUSE_URL", ""))
  if endpoint == "" do
    return Ok(None)
  end
  if !Regex.is_match(~r/\A(?:https:\/\/[^\/?#@\s]+|http:\/\/(?:127\.0\.0\.1|\[::1\])(?::[0-9]+)?)\/?\z/,
    endpoint) do
    return Err("ClickHouse endpoint must be a bare HTTPS or loopback HTTP URL")
  end
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  let default_file = if directory == "" do
    ""
  else
    "#{directory}/clickhouse_password"
  end
  let file = Env.get("BIND_LOGS_CLICKHOUSE_PASSWORD_FILE", default_file)
  let password = case File.read(file) do
    Ok(value) -> String.trim(value)
    Err(_) -> return Err("ClickHouse reader credential is unavailable")
  end
  if password == "" do
    return Err("ClickHouse reader credential is empty")
  end
  Ok(Some(ClickHouseLogReader { endpoint: endpoint, user: "bind_dash", password: password }))
end

fn cursor_json(cursor :: LogCursor) -> Json do
  json { ts_ns: "#{cursor.ts_ns}", rec_seq: U64.to_string(cursor.rec_seq) }
end

pub fn log_row_json(row :: LogRow) -> String do
  # The JSON literal syntax cannot use the Mesh keyword service as a key.
  """
  {"ts_ns":"#{row.cursor.ts_ns}","rec_seq":"#{U64.to_string(row.cursor.rec_seq)}",
   "env":#{Json.encode_string(row.env)},"service":#{Json.encode_string(row.service_name)},
   "release":#{Json.encode_string(row.release)},"severity":#{row.severity},
   "template_id":"#{U64.to_string(row.template_id)}","event_id":"#{U64.to_string(row.event_id)}",
   "body":#{Json.encode_string(row.body)}}
  """
end

fn page_json(page :: LogsPage, inspection :: Option<Json>) -> String do
  let cursor = case page.next_cursor do
    Some(value) -> Json.encode(cursor_json(value))
    None -> "null"
  end
  let rows = String.join(List.map(page.rows, log_row_json), ",")
  let evidence = case inspection do
    Some(value) -> ",\"inspection\":" <> Json.encode(value)
    None -> ""
  end
  "{\"rows\":[#{rows}],\"next_cursor\":#{cursor}#{evidence}}"
end

fn unavailable(request :: Request, origin :: String) -> Response do
  browser_error(request,
    origin,
    503,
    "logs_unavailable",
    "Historical logs are temporarily unavailable.",
    "Retry or narrow the time range.")
end

fn invalid_query(request :: Request, origin :: String, fix :: String) -> Response do
  browser_error(request, origin, 400, "invalid_logs_query", "The log query is invalid.", fix)
end

fn unauthenticated(request :: Request, origin :: String) -> Response do
  browser_error(request,
    origin,
    401,
    "unauthenticated",
    "You are not signed in.",
    "Sign in at /login.")
end

fn respond_to_query(request :: Request,
  origin :: String,
  pool :: PoolHandle,
  reader :: Option<ClickHouseLogReader>) -> Response do
  case browser_post_rejection(request, origin) do
    Some(response) -> return response
    None -> ()
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return unauthenticated(request, origin)
  end
  let project_id = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(project_id) == None do
    return invalid_query(request, origin, "Use the decimal project ID from your session.")
  end
  let project = case authorize_logs(pool, origin, request, token, project_id) do
    Ok(value) -> value
    Err("unauthenticated") -> return unauthenticated(request, origin)
    Err("csrf_mismatch") -> return browser_error(request,
      origin,
      403,
      "csrf_mismatch",
      "The browser request could not be verified.",
      "Refresh the page and retry.")
    Err("project_not_found") -> return browser_error(request,
      origin,
      404,
      "project_not_found",
      "The project was not found.",
      "Open a project listed in your session.")
    Err(_) -> return unavailable(request, origin)
  end
  if Bytes.length(Request.body_bytes(request)) > 65_536 do
    return browser_error(request,
      origin,
      413,
      "logs_query_too_large",
      "The log query body is larger than 64 KiB.",
      "Send fewer or shorter filter values.")
  end
  let query = case decode_logs_query(Request.body(request)) do
    Ok(value) -> value
    Err(error) -> return invalid_query(request, origin, error)
  end
  let client = case reader do
    Some(value) -> value
    None -> return unavailable(request, origin)
  end
  let deletion = case read_project_deletions(pool, project.org_id, project.id) do
    Ok(value) -> value
    Err(_) -> return unavailable(request, origin)
  end
  case read_scoped_logs_with_sql(client, project.id, deletion.journal, query) do
    Ok((page, sql)) ->
      case read_project_deletions(pool, project.org_id, project.id) do
        Ok(current) when current.epoch == deletion.epoch -> browser_response(request,
          origin,
          200,
          page_json(page, if Request.query(request, "inspect") == Some("1") do
            Some(query_inspection(sql, List.length(page.rows), false))
          else
            None
          end),
          %{})
        _ -> unavailable(request, origin)
      end
    Err(LogQueryError.InvalidLogQuery(error)) -> invalid_query(request, origin, error)
    Err(LogQueryError.LogReadUnavailable(_)) -> unavailable(request, origin)
  end
end

pub fn register_logs_route(router :: Router,
  pool :: PoolHandle,
  origin :: String,
  reader :: Option<ClickHouseLogReader>) -> Router do
  HTTP.on_post(router,
    "/v1/projects/:project_id/logs/query",
    fn(request :: Request) do respond_to_query(request, origin, pool, reader) end)
end
