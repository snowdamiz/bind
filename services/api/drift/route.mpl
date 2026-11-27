from BrowserHttp import browser_error, browser_response
from LogsAccess import logs_project_id, visible_project_scope
from Session import authenticate_session, matches_app_origin, read_session_cookie

type DriftRead do
  Inbox
  History
  Report
end

fn positive_bigint(raw :: String) -> Bool do
  if !Regex.is_match(~r/\A[1-9][0-9]{0,18}\z/, raw) do
    return false
  end
  case String.to_int(raw) do
    Some(value) -> value > 0 && "#{value}" == raw
    None -> false
  end
end

fn page_before(request :: Request) -> String!String do
  case Request.query(request, "before") do
    None -> Ok("")
    Some(raw) when positive_bigint(raw) -> Ok(raw)
    _ -> Err("invalid_drift_cursor")
  end
end

fn finding_after(request :: Request) -> String!String do
  let raw = Option.unwrap_or(Request.query(request, "after_finding"), "0")
  if raw == "0" || (positive_bigint(raw) && String.length(raw) <= 10
    && Option.unwrap_or(String.to_int(raw), 0) <= 2147483647) do
    Ok(raw)
  else
    Err("invalid_drift_cursor")
  end
end

fn read(conn :: borrow PgConn, request :: Request, project :: String,
  operation :: DriftRead) -> String!String do
  let (sql, params, missing) = case operation do
    Inbox -> ("SELECT public.drift_inbox_page($1::bigint, nullif($2, '')::bigint)::text AS body",
      [project, page_before(request)?], "project_not_found")
    _ ->
      let repo = Option.unwrap_or(Request.param(request, "repo_id"), "")
      let pull = Option.unwrap_or(Request.param(request, "pull_number"), "")
      if !positive_bigint(repo) || !positive_bigint(pull) do
        return Err("drift_report_not_found")
      end
      case operation do
        History -> ("SELECT public.drift_inbox_history($1::bigint, $2::bigint, $3::bigint, nullif($4, '')::bigint)::text AS body",
          [project, repo, pull, page_before(request)?], "drift_report_not_found")
        _ ->
          let report = Option.unwrap_or(Request.param(request, "report_id"), "")
          if !positive_bigint(report) do
            return Err("drift_report_not_found")
          end
          ("SELECT public.drift_inbox_report($1::bigint, $2::bigint, $3::bigint, $4::bigint, $5::integer)::text AS body",
            [project, repo, pull, report, finding_after(request)?], "drift_report_not_found")
      end
  end
  let rows = Pg.query(conn, sql, params)?
  case rows do
    [row] ->
      let body = Map.get(row, "body")
      if body == "" do Err(missing) else Ok(body) end
    _ -> Err("drift_inbox_unavailable")
  end
end

fn failure(request :: Request, origin :: String, reason :: String) -> Response do
  let (status, code, message, fix) = case reason do
    "unauthenticated" -> (401, reason, "Sign in to view drift reports.", "Sign in and try again.")
    "origin_mismatch" -> (403, reason, "The origin differs from the Bind web app.", "Use the app origin.")
    "project_not_found" -> (404, reason, "The project was not found.", "Open a project listed in your session.")
    "drift_report_not_found" -> (404, reason, "The drift report was not found.", "Reload the drift inbox.")
    "invalid_drift_cursor" -> (400, reason, "The page cursor is invalid.", "Use the cursor from the previous response.")
    _ -> (503, "drift_inbox_unavailable", "Drift reports are temporarily unavailable.", "Try again.")
  end
  browser_error(request, origin, status, code, message, fix)
end

fn respond(request :: Request, pool :: PoolHandle, origin :: String, operation :: DriftRead) -> Response do
  let sent_origin = Request.header(request, "Origin")
  if Option.is_some(sent_origin) && !matches_app_origin(origin, sent_origin) do
    return failure(request, origin, "origin_mismatch")
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return failure(request, origin, "unauthenticated")
  end
  let project = Option.unwrap_or(Request.param(request, "project_id"), "")
  case Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
    let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
    let _ = Option.ok_or(logs_project_id(project), "project_not_found")?
    let _ = visible_project_scope(conn, session, project)?
    let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", [project])?
    read(conn, request, project, operation)
  end) do
    Ok(body) -> browser_response(request, origin, 200, body, %{"Content-Type" => "application/json"})
    Err(reason) -> failure(request, origin, reason)
  end
end

pub fn register_drift_inbox_routes(router :: Router, pool :: PoolHandle, origin :: String) -> Router do
  let inbox = "/v1/projects/:project_id/drift"
  let history = inbox <> "/repos/:repo_id/pulls/:pull_number/reports"
  router
    |> HTTP.on_get(inbox, fn request -> respond(request, pool, origin, DriftRead.Inbox) end)
    |> HTTP.on_get(history, fn request -> respond(request, pool, origin, DriftRead.History) end)
    |> HTTP.on_get(history <> "/:report_id", fn request -> respond(request, pool, origin, DriftRead.Report) end)
end
