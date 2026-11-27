from BrowserHttp import browser_error, browser_response
from LogsAccess import logs_project_id, visible_project
from Session import authenticate_session, matches_app_origin, read_session_cookie

type DashboardRead do
  Head
  EditorCatalog
  Changelog(String)
  Suggestions
end

fn head_json(conn :: borrow PgConn, project :: String, user_id :: String) -> String!String do
  let rows = Pg.query(conn,
    """
    SELECT CASE WHEN octet_length(body) <= 1048576 THEN body END AS body FROM (
      SELECT jsonb_build_object('revision', r.revision::text,
        'can_edit', public.dashboard_user_can_edit($1::bigint, $2::uuid),
        'snapshot', jsonb_build_object(
        'spec_version', coalesce(r.snapshot->'spec_version', '1'::jsonb),
        'pages', coalesce(r.snapshot->'pages', '[]'::jsonb), 'items', (
          SELECT coalesce(jsonb_agg(item.spec - 'validation' ORDER BY item.position), '[]'::jsonb)
          FROM jsonb_array_elements(r.snapshot->'items') WITH ORDINALITY AS item(spec, position)
        )))::text AS body
      FROM (SELECT $1::bigint AS id) AS project
      LEFT JOIN public.dashboards d ON d.project_id = project.id
      LEFT JOIN public.dashboard_revisions r
        ON (r.project_id, r.revision) = (d.project_id, d.head_revision)
    ) AS response
    """,
    [project, user_id])?
  case rows do
    [row] -> response_body(row)
    _ -> Err("dashboard_head_unavailable")
  end
end

fn editor_catalog_json(conn :: borrow PgConn,
  project :: String,
  user_id :: String) -> String!String do
  let access = Pg.query(conn,
    "SELECT public.dashboard_user_can_edit($1::bigint, $2::uuid) AS allowed",
    [project, user_id])?
  case access do
    [row] ->
      if Map.get(row, "allowed") != "t" do
        return Err("dashboard_edit_denied")
      end
    _ -> return Err("dashboard_read_unavailable")
  end
  let rows = Pg.query(conn,
    """
    WITH fields AS (
      SELECT event_type_id, jsonb_agg(jsonb_build_object(
        'id', id, 'name', name, 'label', name, 'retired', retired_at IS NOT NULL,
        'type', CASE
          WHEN field_type IN ('int', 'float') AND semantic = 'money' THEN 'money'
          WHEN field_type IN ('int', 'float') THEN 'number'
          WHEN field_type = 'bool' THEN 'boolean'
          WHEN field_type = 'enum' THEN 'string'
          ELSE field_type END
      ) ORDER BY name, id) AS specs
      FROM public.registry_fields WHERE project_id = $1::bigint
      GROUP BY event_type_id
    )
    SELECT CASE WHEN octet_length(body) <= 1048576 THEN body END AS body FROM (
      SELECT jsonb_build_object('events', (
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', event.id,
          'name', event.name, 'label', event.name, 'fields', coalesce(fields.specs, '[]'::jsonb))
          ORDER BY event.name, event.id), '[]'::jsonb)
        FROM public.registry_event_types event LEFT JOIN fields ON fields.event_type_id = event.id
        WHERE event.project_id = $1::bigint
      ), 'entities', (
        SELECT coalesce(jsonb_agg(jsonb_build_object('ref', id, 'label', name) ORDER BY name, id), '[]'::jsonb)
        FROM public.registry_entities WHERE project_id = $1::bigint
      ), 'alertRules', '[]'::jsonb)::text AS body
    ) AS response
    """,
    [project])?
  case rows do
    [row] -> response_body(row)
    _ -> Err("dashboard_read_unavailable")
  end
end

fn response_body(row :: Map<String, String>) -> String!String do
  let body = Map.get(row, "body")
  if body == "" do
    return Err("dashboard_read_budget_exceeded")
  end
  Ok(body)
end

fn suggestions_json(conn :: borrow PgConn, project :: String, user_id :: String) -> String!String do
  let rows = Pg.query(conn,
    """
    WITH inbox AS (SELECT public.dashboard_read_suggestions($1::bigint, $2::uuid) AS offers)
    SELECT CASE WHEN offers IS NOT NULL THEN jsonb_build_object('suggestions', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'id', offer->'id', 'reason', offer->'reason', 'score', offer->'score',
        'expected_revision', offer->'expected_revision',
        'expires_at', to_char((offer->>'expires_at')::timestamptz AT TIME ZONE 'UTC',
                              'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'operation_count', jsonb_array_length(offer #> '{patch,ops}'),
        'can_accept', coalesce(offer #> '{patch,version}' = '1'::jsonb, false)
          AND offer ->> 'expected_revision' IS NOT DISTINCT FROM
              (SELECT head_revision::text FROM public.dashboards WHERE project_id = $1::bigint),
        'preview', (SELECT coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
          'summary', left(op ->> 'summary', 500), 'title', left(op ->> 'rename_to', 160)
        )) ORDER BY ordinal), '[]'::jsonb)
        FROM jsonb_array_elements(offer #> '{patch,ops}') WITH ORDINALITY AS details(op, ordinal)
        WHERE offer #> '{patch,version}' = '1'::jsonb AND jsonb_typeof(op -> 'summary') = 'string')
      ) ORDER BY position), '[]'::jsonb)
      FROM jsonb_array_elements(offers) WITH ORDINALITY AS stored(offer, position)
    ))::text END AS body FROM inbox
    """,
    [project, user_id])?
  case rows do
    [row] when Map.get(row, "body") != "" -> response_body(row)
    [_] -> Err("dashboard_edit_denied")
    _ -> Err("dashboard_read_unavailable")
  end
end

fn changelog_bound(request :: Request) -> String do
  case Request.query(request, "before") do
    None -> "9223372036854775807"
    Some(cursor) ->
      case String.to_int(cursor) do
        Some(revision) when revision > 0 && "#{revision}" == cursor -> "#{revision - 1}"
        _ -> ""
      end
  end
end

fn changelog_json(conn :: borrow PgConn,
  project :: String,
  upper_revision :: String,
  user_id :: String) -> String!String do
  if upper_revision == "" do
    return Err("invalid_dashboard_cursor")
  end
  let rows = Pg.query(conn,
    """
    WITH candidates AS (
      SELECT * FROM public.dashboard_changelog
      WHERE project_id = $1::bigint AND revision <= $2::bigint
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
          'trigger', trigger, 'summary', left(summary, 512), 'suggested', suggested,
          'changes', (
            SELECT coalesce(jsonb_agg(
              CASE WHEN jsonb_typeof(change->'op') = 'string' AND change->>'op' <> '' THEN
                jsonb_strip_nulls(jsonb_build_object(
                  'op', change->'op',
                  'reason', CASE WHEN jsonb_typeof(change->'reason') = 'string' THEN change->'reason' END,
                  'item', CASE WHEN jsonb_typeof(change->'item') = 'string' THEN change->'item' END,
                  'page', CASE WHEN jsonb_typeof(change->'page') = 'string' THEN change->'page' END,
                  'items', CASE WHEN jsonb_typeof(change->'items') = 'array' THEN
                    CASE WHEN NOT jsonb_path_exists(change->'items', 'strict $[*] ? (@.type() != "string")')
                      THEN change->'items' END
                    END,
                  'pages', CASE WHEN jsonb_typeof(change->'pages') = 'array' THEN
                    CASE WHEN NOT jsonb_path_exists(change->'pages', 'strict $[*] ? (@.type() != "string")')
                      THEN change->'pages' END
                    END
                ))
              END ORDER BY position
            ), '[]'::jsonb)
            FROM jsonb_array_elements(page.changes) WITH ORDINALITY AS change_rows(change, position)
          ),
          'created_at', to_char(created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        ) ORDER BY revision DESC), '[]'::jsonb),
        'next_before', CASE WHEN (SELECT count(*) FROM candidates) > 50 THEN min(revision)::text END
      )::text AS body FROM page
    ) AS response
    """,
    [project, upper_revision, user_id])?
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
                Head -> head_json(conn, "#{project}", session.user_id)
                EditorCatalog -> editor_catalog_json(conn, "#{project}", session.user_id)
                Changelog(before) -> changelog_json(conn, "#{project}", before, session.user_id)
                Suggestions -> suggestions_json(conn, "#{project}", session.user_id)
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
    "dashboard_edit_denied" -> browser_error(request,
      origin,
      403,
      code,
      "You do not have permission to edit this dashboard.",
      "Ask a project editor.")
    "invalid_dashboard_cursor" -> browser_error(request,
      origin,
      400,
      code,
      "The dashboard cursor is invalid.",
      "Use next_before from the previous response.")
    _ -> browser_error(request,
      origin,
      503,
      "dashboard_read_unavailable",
      "The dashboard is temporarily unavailable.",
      "Try again.")
  end
end

fn respond(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  read :: DashboardRead) -> Response do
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
      fn(request :: Request) -> respond(request, pool, origin, Head) end)
    |> HTTP.on_get("/v1/projects/:project_id/dashboard/catalog",
      fn(request :: Request) -> respond(request, pool, origin, EditorCatalog) end)
    |> HTTP.on_get("/v1/projects/:project_id/dashboard/changelog",
      fn(request :: Request) -> respond(request,
        pool,
        origin,
        Changelog(changelog_bound(request))) end)
    |> HTTP.on_get("/v1/projects/:project_id/dashboard/suggestions",
      fn(request :: Request) -> respond(request, pool, origin, Suggestions) end)
end
