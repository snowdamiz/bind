from BrowserHttp import browser_error, browser_post_rejection, browser_response
from LogsAccess import logs_project_id, visible_project_scope
from RecordJson import JsonValue, parse_json_value
from Session import (
  allow_session_mutation,
  authenticate_session,
  matches_app_origin,
  read_session_cookie
)

fn decode_policy(request :: Request) -> (String, String)!String do
  if Bytes.length(Request.body_bytes(request)) > 128 do
    return Err("invalid_autonomy")
  end
  let value = Result.map_err(parse_json_value(Request.body(request)),
    fn _ -> "invalid_autonomy" end)?
  let (raw_mode, raw_version) = case value do
    JsonObject([("mode", JsonString(mode)), ("expected_version", JsonString(version))]) -> (mode,
      version)
    JsonObject([("expected_version", JsonString(version)), ("mode", JsonString(mode))]) -> (mode,
      version)
    _ -> return Err("invalid_autonomy")
  end
  if !List.contains(["automatic", "suggest_only", "off"], raw_mode) do
    return Err("invalid_autonomy")
  end
  case String.to_int(raw_version) do
    Some(version) when version >= 0 && "#{version}" == raw_version -> Ok((raw_mode, raw_version))
    _ -> Err("invalid_autonomy")
  end
end

fn policy_body(rows :: List<Map<String, String>>) -> String!String do
  case rows do
    [row] ->
      case Map.get(row, "status") do
        "ok" -> Ok(Map.get(row, "body"))
        "not_found" -> Err("project_not_found")
        "denied" -> Err("autonomy_edit_denied")
        "stale" -> Err("autonomy_stale")
        "invalid" -> Err("invalid_autonomy")
        _ -> Err("autonomy_unavailable")
      end
    _ -> Err("autonomy_unavailable")
  end
end

fn policy_request(pool :: PoolHandle,
  request :: Request,
  token :: String,
  requested :: String,
  origin :: String,
  ip_header :: String,
  changing :: Bool) -> String!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      if changing
        && !allow_session_mutation(session,
          origin,
          Request.header(request, "Origin"),
          Request.header(request, "Content-Type"),
          Request.header(request, "X-CSRF-Token")) do
        return Err("csrf_mismatch")
      end
      let project = visible_project_scope(conn, session, requested)?
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project.id}"])?
      let rows = if changing do
        let (mode, version) = decode_policy(request)?
        let client = if ip_header == "" do
          ""
        else
          Option.unwrap_or(Request.header(request, ip_header), "")
        end
        let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
        Pg.query(conn,
          """
        SELECT receipt->>'status' AS status, (receipt - 'status')::text AS body FROM (
          SELECT public.dashboard_update_autonomy($1::bigint, $2::uuid, $3::bigint,
            $4::public.dashboard_autoplay, nullif($5, '')::inet, nullif($6, '')) AS receipt
        ) AS policy
        """,
          ["#{project.id}", session.user_id, version, mode, client, agent])?
      else
        Pg.query(conn,
          """
        SELECT receipt->>'status' AS status, (receipt - 'status')::text AS body FROM (
          SELECT public.dashboard_read_autonomy($1::bigint, $2::uuid) AS receipt
        ) AS policy
        """,
          ["#{project.id}", session.user_id])?
      end
      policy_body(rows)
    end)
end

fn failure(request :: Request, origin :: String, reason :: String) -> Response do
  let (status, code, message, fix) = case reason do
    "unauthenticated" -> (401, reason, "You are not signed in.", "Sign in and retry.")
    "csrf_mismatch" -> (403,
      reason,
      "The browser request could not be verified.",
      "Refresh the page and retry.")
    "project_not_found" -> (404,
      reason,
      "The project was not found.",
      "Open a project listed in your session.")
    "autonomy_edit_denied" -> (403,
      reason,
      "Only a project owner or admin can change dashboard autonomy.",
      "Ask a project owner or admin.")
    "autonomy_stale" -> (409,
      reason,
      "Dashboard autonomy changed while you were editing.",
      "Load the current setting and try again.")
    "invalid_autonomy" -> (400,
      reason,
      "The dashboard autonomy request is invalid.",
      "Use a supported mode and the current policy version.")
    _ -> (503,
      "autonomy_unavailable",
      "Dashboard autonomy is temporarily unavailable.",
      "Try again.")
  end
  browser_error(request, origin, status, code, message, fix)
end

fn respond(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  ip_header :: String,
  changing :: Bool) -> Response do
  if changing do
    case browser_post_rejection(request, origin) do
      Some(rejected) -> return rejected
      None -> ()
    end
  else
    let sent_origin = Request.header(request, "Origin")
    if Option.is_some(sent_origin) && !matches_app_origin(origin, sent_origin) do
      return browser_error(request,
        origin,
        403,
        "origin_mismatch",
        "This request did not come from the Bind web app.",
        "Send the request from the app origin.")
    end
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return failure(request, origin, "unauthenticated")
  end
  let requested = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(requested) == None do
    return failure(request, origin, "project_not_found")
  end
  case policy_request(pool, request, token, requested, origin, ip_header, changing) do
    Ok(body) -> browser_response(request,
      origin,
      200,
      body,
      %{"Content-Type" => "application/json"})
    Err(reason) -> failure(request, origin, reason)
  end
end

pub fn register_dashboard_autonomy(router :: Router,
  pool :: PoolHandle,
  origin :: String) -> Router do
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  router
    |> HTTP.on_get("/v1/projects/:project_id/settings/dashboard-autonomy",
      fn(request :: Request) -> respond(request, pool, origin, ip_header, false) end)
    |> HTTP.on_post("/v1/projects/:project_id/settings/dashboard-autonomy",
      fn(request :: Request) -> respond(request, pool, origin, ip_header, true) end)
end
