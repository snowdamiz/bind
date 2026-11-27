from BrowserHttp import browser_error, browser_post_rejection, browser_response
from LogsAccess import VisibleProject, logs_project_id, visible_project_scope
from RecordJson import JsonValue, parse_json_value
from Session import (
  allow_session_mutation,
  authenticate_session,
  matches_app_origin,
  read_session_cookie
)

struct ModelProcessingState do
  enabled :: Bool
  revision :: String
  can_edit :: Bool
end

fn decode_processing_update(request :: Request) -> (Bool, String)!String do
  if Bytes.length(Request.body_bytes(request)) > 128 do
    return Err("invalid_model_processing")
  end
  let (enabled, revision) = case parse_json_value(Request.body(request)) do
    Ok(JsonObject([("enabled", JsonBool(value)), ("expected_revision", JsonString(version))])) -> (value,
      version)
    Ok(JsonObject([("expected_revision", JsonString(version)), ("enabled", JsonBool(value))])) -> (value,
      version)
    _ -> return Err("invalid_model_processing")
  end
  case String.to_int(revision) do
    Some(version) when version >= 0 && "#{version}" == revision -> Ok((enabled, revision))
    _ -> Err("invalid_model_processing")
  end
end

fn read_processing(conn :: borrow PgConn,
  project :: VisibleProject,
  user :: String) -> ModelProcessingState!String do
  let rows = Pg.query(conn,
    """
    SELECT state.enabled, state.revision, member.role IN ('owner', 'admin') AS can_edit
    FROM public.project_model_processing_read($1::bigint) AS state
    JOIN public.memberships AS member ON (member.org_id, member.user_id) = ($2::uuid, $3::uuid)
    """,
    ["#{project.id}", project.org_id, user])?
  case rows do
    [row] -> Ok(ModelProcessingState {
      enabled: Map.get(row, "enabled") == "t",
      revision: Map.get(row, "revision"),
      can_edit: Map.get(row, "can_edit") == "t"
    })
    _ -> Err("project_not_found")
  end
end

fn update_processing(conn :: borrow PgConn,
  request :: Request,
  project :: Int,
  ip_header :: String) -> ModelProcessingState!String do
  let (enabled, revision) = decode_processing_update(request)?
  let client = if ip_header == "" do
    ""
  else
    Option.unwrap_or(Request.header(request, ip_header), "")
  end
  let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
  let updated = Pg.query(conn,
    """
    SELECT outcome, enabled, revision FROM public.project_model_processing_set(
      $1::bigint, $2::bigint, $3::boolean, nullif($4, '')::inet, nullif($5, ''))
    """,
    ["#{project}", revision, Json.encode_bool(enabled), client, agent])
  case updated do
    Err(reason) when String.contains(reason,
      "project model processing access denied") -> Err("model_processing_edit_denied")
    Ok([row]) ->
      case Map.get(row, "outcome") do
        "updated" | "unchanged" -> Ok(ModelProcessingState {
          enabled: Map.get(row, "enabled") == "t",
          revision: Map.get(row, "revision"),
          can_edit: true
        })
        "conflict" -> Err("model_processing_stale")
        _ -> Err("model_processing_unavailable")
      end
    _ -> Err("model_processing_unavailable")
  end
end

fn processing_request(pool :: PoolHandle,
  request :: Request,
  origin :: String,
  ip_header :: String,
  changing :: Bool,
  token :: String,
  requested :: String) -> ModelProcessingState!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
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
      let state = read_processing(conn, project, session.user_id)?
      if !changing do
        return Ok(state)
      end
      if !state.can_edit do
        return Err("model_processing_edit_denied")
      end
      update_processing(conn, request, project.id, ip_header)
    end)
end

fn processing_failure(request :: Request, origin :: String, reason :: String) -> Response do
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
    "model_processing_edit_denied" -> (403,
      reason,
      "Only a project owner or admin can change model processing.",
      "Ask a project owner or admin.")
    "model_processing_stale" -> (409,
      reason,
      "Model processing changed while you were editing.",
      "Load the current setting and try again.")
    "invalid_model_processing" -> (400,
      reason,
      "The model processing request is invalid.",
      "Send an enabled flag and the current revision.")
    _ -> (503,
      "model_processing_unavailable",
      "Model processing settings are temporarily unavailable.",
      "Try again.")
  end
  browser_error(request, origin, status, code, message, fix)
end

fn respond_processing(request :: Request,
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
    None -> return processing_failure(request, origin, "unauthenticated")
  end
  let requested = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(requested) == None do
    return processing_failure(request, origin, "project_not_found")
  end
  case processing_request(pool, request, origin, ip_header, changing, token, requested) do
    Ok(state) ->
      let body = Json.encode(json {
        enabled: state.enabled,
        revision: state.revision,
        can_edit: state.can_edit
      })
      browser_response(request, origin, 200, body, %{"Content-Type" => "application/json"})
    Err(error) -> processing_failure(request, origin, error)
  end
end

pub fn register_model_processing(router :: Router,
  pool :: PoolHandle,
  origin :: String) -> Router do
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  let route = "/v1/projects/:project_id/settings/model-processing"
  router
    |> HTTP.on_get(route,
      fn(request :: Request) -> respond_processing(request, pool, origin, ip_header, false) end)
    |> HTTP.on_post(route,
      fn(request :: Request) -> respond_processing(request, pool, origin, ip_header, true) end)
end
