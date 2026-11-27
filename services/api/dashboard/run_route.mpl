from BrowserHttp import browser_error, browser_post_rejection, browser_response
from LogsAccess import logs_project_id, visible_project_scope
from RecordJson import JsonValue, parse_json_value
from Session import allow_session_mutation, authenticate_session, read_session_cookie

fn request_id(raw :: String) -> String!String do
  if String.length(raw) <= 256 do
    case parse_json_value(raw) do
      Ok(JsonObject([("request_id", JsonString(id))])) ->
        if id != "00000000-0000-0000-0000-000000000000" &&
           Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, id) do
          return Ok(id)
        end
      _ -> ()
    end
  end
  Err("invalid_dashboard_run_request")
end

fn admit(pool :: PoolHandle, request :: Request, origin :: String, token :: String,
  requested :: String) -> (String, String)!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
    let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
    if !allow_session_mutation(session, origin, Request.header(request, "Origin"),
      Request.header(request, "Content-Type"), Request.header(request, "X-CSRF-Token")) do
      return Err("csrf_mismatch")
    end
    let project = visible_project_scope(conn, session, requested)?
    let id = request_id(Request.body(request))?
    let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project.id}"])?
    let rows = Pg.query(conn, "SELECT public.dashboard_request_run($1::bigint, $2::uuid)::text AS receipt",
      ["#{project.id}", id])?
    let receipt = Map.get(List.head(rows), "receipt")
    let admission = Json.as_string(Json.object_get(Json.parse(receipt)?, "admission")?)?
    Ok((admission, receipt))
  end)
end

fn failure(request :: Request, origin :: String, reason :: String) -> Response do
  let (status, code, message, fix) = case reason do
    "unauthenticated" -> (401, reason, "You are not signed in.", "Sign in at /login.")
    "csrf_mismatch" -> (403, reason, "The dashboard request could not be verified.", "Refresh the page and try again.")
    "project_not_found" | "scope_denied" -> (404, "project_not_found", "Project not found.", "Check the project ID.")
    "actor_denied" -> (403, "dashboard_edit_denied", "You cannot request dashboard suggestions for this project.",
      "Ask a project editor to request suggestions.")
    "invalid_dashboard_run_request" -> (400, reason, "The dashboard request ID is invalid.",
      "Send only request_id with a lowercase, hyphenated, nonzero UUID.")
    "request_conflict" -> (409, "dashboard_run_request_conflict", "That request ID is already in use.",
      "Generate a new request ID for a new request.")
    "busy" -> (409, "dashboard_run_active", "A dashboard run is already active.",
      "Wait for that run to finish, then retry with the same request ID.")
    "quota" -> (429, "dashboard_run_quota", "This project reached its six dashboard requests per hour.",
      "Retry with the same request ID when the oldest admission is over an hour old.")
    "deletion_changed" -> (409, "dashboard_run_deletion_changed", "Project data changed during the request.",
      "Refresh the project and retry once data deletion settles.")
    _ -> (503, "dashboard_run_unavailable", "Dashboard request admission is temporarily unavailable.",
      "Retry with the same request ID.")
  end
  browser_error(request, origin, status, code, message, fix)
end

fn respond(request :: Request, pool :: PoolHandle, origin :: String) -> Response do
  case browser_post_rejection(request, origin) do
    Some(rejected) -> return rejected
    None -> ()
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return failure(request, origin, "unauthenticated")
  end
  let requested = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(requested) == None do return failure(request, origin, "project_not_found") end
  case admit(pool, request, origin, token, requested) do
    Ok((admission, receipt)) when admission == "admitted" || admission == "replay" ->
      browser_response(request, origin, if admission == "admitted" do 202 else 200 end,
      receipt, %{"Content-Type" => "application/json"})
    Ok((reason, _)) -> failure(request, origin, reason)
    Err(reason) -> failure(request, origin, reason)
  end
end

pub fn register_dashboard_run_routes(router :: Router, pool :: PoolHandle, origin :: String) -> Router do
  HTTP.on_post(router, "/v1/projects/:project_id/dashboards/runs",
    fn(request :: Request) -> respond(request, pool, origin) end)
end
