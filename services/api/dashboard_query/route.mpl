from BrowserHttp import browser_error, browser_post_rejection, browser_response
from DashboardQuery.Execution import DashboardQueryBackend, DashboardQueryError, run_series
from Ir.Series.SeriesIr import decode_series_ir
from LogsAccess import logs_project_id, visible_project
from Session import allow_session_mutation, authenticate_session, read_session_cookie

fn authorize(pool :: PoolHandle,
  request :: Request,
  origin :: String,
  token :: String,
  requested :: String) -> (String, Int)!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      if !allow_session_mutation(session,
        origin,
        Request.header(request, "Origin"),
        Request.header(request, "Content-Type"),
        Request.header(request, "X-CSRF-Token")) do
        return Err("csrf_mismatch")
      end
      let project = visible_project(conn, session, requested)?
      # visible_project leaves the organization of the verified membership set.
      let org = Pg.query(conn, "SELECT current_setting('bind.org_id') AS org_id", [])?
      case org do
        [row] -> Ok((Map.get(row, "org_id"), project))
        _ -> Err("dashboard_project_scope_unavailable")
      end
    end)
end

fn unavailable(request :: Request, origin :: String) -> Response do
  browser_error(request,
    origin,
    503,
    "dashboard_query_unavailable",
    "Dashboard queries are temporarily unavailable.",
    "Try again.")
end

fn invalid(request :: Request, origin :: String, message :: String) -> Response do
  browser_error(request,
    origin,
    400,
    "invalid_dashboard_query",
    "The series query is invalid.",
    message)
end

fn auth_error(request :: Request, origin :: String, error :: String) -> Response do
  case error do
    "unauthenticated" -> browser_error(request,
      origin,
      401,
      error,
      "You are not signed in.",
      "Sign in at /login.")
    "csrf_mismatch" -> browser_error(request,
      origin,
      403,
      error,
      "The browser request could not be verified.",
      "Refresh the page and retry.")
    "project_not_found" -> browser_error(request,
      origin,
      404,
      error,
      "The project was not found.",
      "Open a project listed in your session.")
    _ -> unavailable(request, origin)
  end
end

fn respond(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  backend :: Option<DashboardQueryBackend>) -> Response do
  case browser_post_rejection(request, origin) do
    Some(rejection) -> return rejection
    None -> ()
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(token) -> token
    None -> return auth_error(request, origin, "unauthenticated")
  end
  let requested = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(requested) == None do
    return auth_error(request, origin, "project_not_found")
  end
  let (org, project) = case authorize(pool, request, origin, token, requested) do
    Ok(scope) -> scope
    Err(error) -> return auth_error(request, origin, error)
  end
  if Bytes.length(Request.body_bytes(request)) > 65_536 do
    return browser_error(request,
      origin,
      413,
      "dashboard_query_too_large",
      "The series query body is larger than 64 KiB.",
      "Send fewer or shorter filter values.")
  end
  let now_ms = DateTime.to_unix_ms(DateTime.utc_now())
  let ir = case decode_series_ir(Request.body(request), now_ms * 1_000_000) do
    Ok(ir) -> ir
    Err(error) -> return invalid(request, origin, error)
  end
  let engine = case backend do
    Some(engine) -> engine
    None -> return unavailable(request, origin)
  end
  case run_series(engine, pool, org, project, ir, now_ms) do
    Ok(body) -> browser_response(request, origin, 200, body, %{})
    Err(DashboardQueryError.InvalidQuery(error)) -> invalid(request, origin, error)
    Err(DashboardQueryError.QueryUnavailable) -> unavailable(request, origin)
  end
end

pub fn register_dashboard_query_route(router :: Router,
  pool :: PoolHandle,
  origin :: String,
  backend :: Option<DashboardQueryBackend>) -> Router do
  HTTP.on_post(router,
    "/v1/projects/:project_id/dashboard/query",
    fn(request :: Request) do respond(request, pool, origin, backend) end)
end
