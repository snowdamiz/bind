from BrowserHttp import browser_error, browser_response
from ChatResultStore import ResultKind, read_web_preview, read_web_result
from DashboardReferences import dashboard_member
from LogsAccess import logs_project_id, visible_project_scope
from PreviewItem import check_preview_item_shape
from RecordJson import JsonValue, encode_json_value, parse_json_value
from ResultAuthority import ResultThread, exact_uuid
from ResultWire import parse_result_number
from Session import authenticate_session, matches_app_origin, read_session_cookie

fn authorize_result_thread(pool :: PoolHandle, token :: String,
  project_id :: String, thread_id :: String) -> ResultThread!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
    let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
    let project = visible_project_scope(conn, session, project_id)?
    Ok(ResultThread { project_id: project.id, org_id: project.org_id,
      user_id: session.user_id, thread_id: thread_id })
  end)
end

fn preview_binding(value :: JsonValue) -> JsonValue!String do
  let fields = case (dashboard_member(value, "binding"), dashboard_member(value, "rows")) do
    (JsonString(binding), JsonArray(rows)) -> Ok([("binding", JsonString(binding)), ("rows", JsonArray(rows))])
    _ -> Err("chat_result_unavailable")
  end?
  let sql = case dashboard_member(value, "compiled_sql") do
    JsonString(text) -> [("compiled_sql", JsonString(text))]
    _ -> []
  end
  let duration = case dashboard_member(value, "duration_ms") do
    JsonNumber(number) -> [("duration_ms", JsonNumber(number))]
    _ -> []
  end
  Ok(JsonObject(fields ++ sql ++ duration))
end

fn public_preview(web_json :: String) -> String!String do
  let web = parse_json_value(web_json)?
  case (dashboard_member(web, "results"), dashboard_member(web, "fits_dashboard_limits")) do
    (JsonArray(results), JsonBool(fits)) ->
      let bindings = for result in results do preview_binding(result)? end
      encode_json_value(JsonObject([
        ("results", JsonArray(bindings)),
        ("fits_dashboard_limits", JsonBool(fits))
      ]))
    _ -> Err("chat_result_unavailable")
  end
end

fn load_result(pool :: PoolHandle,
  token :: String,
  project_id :: String,
  thread_id :: String,
  result_id :: String,
  preview_id :: Option<String>) -> String!String do
  if logs_project_id(project_id) == None
    || !exact_uuid(thread_id)
    || parse_result_number(result_id) == None do
    return Err("chat_result_not_found")
  end
  let thread = authorize_result_thread(pool, token, project_id, thread_id)?
  case preview_id do
    Some(id) ->
      let preview = Option.ok_or(read_web_preview(pool, thread, result_id, id)?,
        "chat_result_not_found")?
      let item = Result.map_err(parse_json_value(preview.item_spec),
        fn _ -> "chat_result_not_found" end)?
      let _ = Result.map_err(check_preview_item_shape(item), fn _ -> "chat_result_not_found" end)?
      let data = public_preview(preview.web_json)?
      return Ok("{\"kind\":\"preview\",\"result_id\":#{Json.encode_string(result_id)},"
        <> "\"preview_id\":#{Json.encode_string(id)},\"item\":#{preview.item_spec},\"data\":#{data}}")
    None -> ()
  end
  let result = Option.ok_or(read_web_result(pool, thread, result_id)?, "chat_result_not_found")?
  let (kind, data) = case result.kind do
    QueryResult -> ("query", result.web_json)
    PreviewResult -> ("preview", public_preview(result.web_json)?)
  end
  # Keep the ledger's exact number tokens when embedding its public JSON.
  Ok("{\"kind\":\"#{kind}\",\"result_id\":#{Json.encode_string(result.result_id)},\"data\":#{data}}")
end

fn result_error(request :: Request, origin :: String, reason :: String) -> Response do
  let (status, code, message, fix) = case reason do
    "unauthenticated" -> (401, reason, "Sign in to view this chat result.", "Sign in and try again.")
    "project_not_found" | "result_scope_denied" | "result_authority_changed" | "chat_result_not_found" ->
      (404, "chat_result_not_found", "This chat result is unavailable.", "Open a current result from this thread.")
    _ -> (503, "chat_result_unavailable", "Chat results are temporarily unavailable.", "Try again.")
  end
  browser_error(request, origin, status, code, message, fix)
end

fn respond(request :: Request, pool :: PoolHandle, origin :: String) -> Response do
  let sent_origin = Request.header(request, "Origin")
  if Option.is_some(sent_origin) && !matches_app_origin(origin, sent_origin) do
    return browser_error(request, origin, 403, "origin_mismatch",
      "This request did not come from the Bind web app.", "Send the request from the app origin.")
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return result_error(request, origin, "unauthenticated")
  end
  let project = Option.unwrap_or(Request.param(request, "project_id"), "")
  let thread = Option.unwrap_or(Request.param(request, "thread"), "")
  let result = Option.unwrap_or(Request.param(request, "result"), "")
  case load_result(pool, token, project, thread, result, Request.param(request, "preview")) do
    Ok(body) -> browser_response(request, origin, 200, body, %{"Content-Type" => "application/json"})
    Err(reason) -> result_error(request, origin, reason)
  end
end

pub fn register_chat_result_route(router :: Router,
  pool :: PoolHandle,
  origin :: String) -> Router do
  let handler = fn(request :: Request) -> respond(request, pool, origin) end
  router
    |> HTTP.on_get("/v1/projects/:project_id/chat/threads/:thread/results/:result", handler)
    |> HTTP.on_get("/v1/projects/:project_id/chat/threads/:thread/results/:result/previews/:preview",
      handler)
end
