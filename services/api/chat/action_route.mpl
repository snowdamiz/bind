from BrowserHttp import browser_error, browser_response
from ChatActions import ActionReview, action_outcome_fields, read_thread_action_review
from LogsAccess import logs_project_id, visible_project_scope
from RecordJson import JsonValue, encode_json_value
from ResultAuthority import ResultThread, exact_uuid
from Session import authenticate_session, matches_app_origin, read_session_cookie

fn review_json(action_id :: String, review :: ActionReview) -> String!String do
  case review do
    AppliedReview(receipt) ->
      let (kind, target, version) = action_outcome_fields(receipt.outcome)
      Ok(Json.encode(json {
        action_id: receipt.action_id,
        status: "applied",
        kind: kind,
        target_id: target,
        version: version
      }))
    PendingReview(kind, target, title, changed) ->
      let diff = if kind == "update_item" do
        [("changed_fields", JsonArray(List.map(changed, fn field -> JsonString(field) end)))]
      else
        []
      end
      encode_json_value(JsonObject([
        ("action_id", JsonString(action_id)),
        ("status", JsonString("pending")),
        ("kind", JsonString(kind)),
        ("target_id", JsonString(target)),
        ("title", JsonString(title))
      ]
        ++ diff))
  end
end

fn load_review(pool :: PoolHandle,
  token :: String,
  project_id :: String,
  thread_id :: String,
  action_id :: String) -> String!String do
  if logs_project_id(project_id) == None || !exact_uuid(thread_id) || !exact_uuid(action_id) do
    return Err("action_scope_denied")
  end
  let thread = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      let project = visible_project_scope(conn, session, project_id)?
      Ok(ResultThread {
        project_id: project.id,
        org_id: project.org_id,
        user_id: session.user_id,
        thread_id: thread_id
      })
    end)?
  let review = read_thread_action_review(pool, token, thread, action_id)?
  review_json(action_id, review)
end

fn respond(request :: Request, pool :: PoolHandle, origin :: String) -> Response do
  let sent_origin = Request.header(request, "Origin")
  if Option.is_some(sent_origin) && !matches_app_origin(origin, sent_origin) do
    return browser_error(request,
      origin,
      403,
      "origin_mismatch",
      "This request did not come from the Bind web app.",
      "Send the request from the app origin.")
  end
  let result = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(token) ->
      let project = Option.unwrap_or(Request.param(request, "project_id"), "")
      let thread = Option.unwrap_or(Request.param(request, "thread"), "")
      let action = Option.unwrap_or(Request.param(request, "action"), "")
      load_review(pool, token, project, thread, action)
    None -> Err("unauthenticated")
  end
  case result do
    Ok(body) -> browser_response(request,
      origin,
      200,
      body,
      %{"Content-Type" => "application/json"})
    Err("unauthenticated") -> browser_error(request,
      origin,
      401,
      "unauthenticated",
      "Sign in to review this chat action.",
      "Sign in and try again.")
    Err("project_not_found") | Err("action_scope_denied") | Err("action_authority_changed") ->
      browser_error(request,
        origin,
        404,
        "chat_action_not_found",
        "This chat action is unavailable.",
        "Open a current action from this thread.")
    Err(_) -> browser_error(request,
      origin,
      503,
      "chat_action_unavailable",
      "Chat actions are temporarily unavailable.",
      "Try again.")
  end
end

pub fn register_chat_action_route(router :: Router,
  pool :: PoolHandle,
  origin :: String) -> Router do
  HTTP.on_get(router,
    "/v1/projects/:project_id/chat/threads/:thread/actions/:action",
    fn(request :: Request) -> respond(request, pool, origin) end)
end
