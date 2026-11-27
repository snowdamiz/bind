from BrowserHttp import browser_error, browser_response
from LogsAccess import logs_project_id, visible_project
from Session import authenticate_session, matches_app_origin, read_session_cookie

type DashboardRead do
  Head
  Changelog(String)
end

fn head_json(conn :: borrow PgConn, project :: String) -> String!String do
  let rows = Pg.query(conn,
    """
    SELECT CASE WHEN octet_length(body) <= 1048576 THEN body END AS body FROM (
      SELECT jsonb_build_object('revision', r.revision::text, 'snapshot', jsonb_build_object(
        'spec_version', r.snapshot->'spec_version', 'pages', r.snapshot->'pages', 'items', (
          SELECT coalesce(jsonb_agg(item.spec - 'validation' ORDER BY item.position), '[]'::jsonb)
          FROM jsonb_array_elements(r.snapshot->'items') WITH ORDINALITY AS item(spec, position)
        )))::text AS body
      FROM public.dashboards d JOIN public.dashboard_revisions r
        ON (r.project_id, r.revision) = (d.project_id, d.head_revision)
      WHERE d.project_id = $1::bigint
    ) AS response
    """,
    [project])?
  case rows do
    [] -> Ok("{\"revision\":null,\"snapshot\":{\"spec_version\":1,\"pages\":[],\"items\":[]}}")
    [row] -> response_body(row)
    _ -> Err("dashboard_head_unavailable")
  end
end

fn response_body(row :: Map<String, String>) -> String!String do
  let body = Map.get(row, "body")
  if body == "" do
    return Err("dashboard_read_budget_exceeded")
  end
  Ok(body)
end

fn changelog_json(conn :: borrow PgConn,
  project :: String,
  before :: String,
  user_id :: String) -> String!String do
  let rows = Pg.query(conn,
    """
    WITH candidates AS (
      SELECT * FROM public.dashboard_changelog
      WHERE project_id = $1::bigint AND (nullif($2, '') IS NULL OR revision < nullif($2, '')::bigint)
      ORDER BY revision DESC LIMIT 51
    ), page AS (
      SELECT * FROM candidates ORDER BY revision DESC LIMIT 50
    )
    SELECT CASE WHEN octet_length(body) <= 1048576 THEN body END AS body FROM (
      SELECT jsonb_build_object(
        'head_revision', (SELECT head_revision::text FROM public.dashboards WHERE project_id = $1::bigint),
        'can_revert', public.dashboard_user_can_edit($1::bigint, $3::uuid),
        'entries', coalesce(jsonb_agg(jsonb_build_object(
          'revision', revision::text, 'base_revision', base_revision::text,
          'reverts_revision', reverts_revision::text,
          'actor', jsonb_build_object('kind', actor_kind, 'id', actor_id),
          'trigger', trigger, 'summary', summary, 'changes', changes, 'suggested', suggested,
          'created_at', to_char(created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        ) ORDER BY revision DESC), '[]'::jsonb),
        'next_before', CASE WHEN (SELECT count(*) FROM candidates) > 50 THEN min(revision)::text END
      )::text AS body FROM page
    ) AS response
    """,
    [project, before, user_id])?
  case rows do
    [row] -> response_body(row)
    _ -> Err("dashboard_changelog_unavailable")
  end
end

fn load_dashboard(pool :: PoolHandle,
  token :: String,
  project_id :: String,
  read :: DashboardRead) -> String!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      let project = visible_project(conn, session, project_id)?
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project}"])?
      let authority = Pg.query(conn,
        "SELECT decision FROM public.deletion_read_snapshot($1::bigint)",
        ["#{project}"])?
      case authority do
        [row] ->
          case Map.get(row, "decision") do
            "exclude_records" ->
              case read do
                Head -> head_json(conn, "#{project}")
                Changelog(before) -> changelog_json(conn, "#{project}", before, session.user_id)
              end
            "project_deleted" -> Err("project_not_found")
            _ -> Err("dashboard_read_unavailable")
          end
        _ -> Err("dashboard_read_unavailable")
      end
    end)
end

fn read_error(request :: Request, origin :: String, code :: String) -> Response do
  case code do
    "unauthenticated" -> browser_error(request,
      origin,
      401,
      code,
      "You are not signed in.",
      "Sign in at /login.")
    "project_not_found" -> browser_error(request,
      origin,
      404,
      code,
      "The project was not found.",
      "Open a project listed in your session.")
    _ -> browser_error(request,
      origin,
      503,
      "dashboard_read_unavailable",
      "The dashboard is temporarily unavailable.",
      "Try again.")
  end
end

fn valid_cursor(cursor :: String) -> Bool do
  case String.to_int(cursor) do
    Some(revision) -> revision > 0 && "#{revision}" == cursor
    None -> false
  end
end

fn respond(request :: Request, pool :: PoolHandle, origin :: String, history :: Bool) -> Response do
  let request_origin = Request.header(request, "Origin")
  if Option.is_some(request_origin) && !matches_app_origin(origin, request_origin) do
    return browser_error(request,
      origin,
      403,
      "origin_mismatch",
      "This request did not come from the Bind web app.",
      "Send the request from the app origin.")
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return read_error(request, origin, "unauthenticated")
  end
  let project = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(project) == None do
    return read_error(request, origin, "project_not_found")
  end
  let read = if history do
    case Request.query(request, "before") do
      None -> Changelog("")
      Some(cursor) when valid_cursor(cursor) -> Changelog(cursor)
      _ -> return browser_error(request,
        origin,
        400,
        "invalid_dashboard_cursor",
        "The dashboard cursor is invalid.",
        "Use next_before from the previous response.")
    end
  else
    Head
  end
  case load_dashboard(pool, token, project, read) do
    Ok(body) -> browser_response(request,
      origin,
      200,
      body,
      %{"Content-Type" => "application/json"})
    Err(reason) -> read_error(request, origin, reason)
  end
end

pub fn register_dashboard_read_routes(router :: Router,
  pool :: PoolHandle,
  origin :: String) -> Router do
  router
    |> HTTP.on_get("/v1/projects/:project_id/dashboard",
      fn(request :: Request) -> respond(request, pool, origin, false) end)
    |> HTTP.on_get("/v1/projects/:project_id/dashboard/changelog",
      fn(request :: Request) -> respond(request, pool, origin, true) end)
end
