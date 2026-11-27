from BrowserHttp import browser_error, browser_post_rejection, browser_response
from Dashboard.SaveQuery import dashboard_save_dependencies
from DashboardSave import (
  DashboardSaveActor,
  DashboardSaveRequest,
  publish_dashboard_save,
  validate_dashboard_save
)
from DashboardValidation import DashboardRefreshBudget
from DeletionJournal import read_project_deletions
from LogsAccess import VisibleProject, logs_project_id, visible_project_scope
from QueryExecution import QueryExecutor, QueryScope
from RecordJson import JsonValue, encode_json_value, parse_json_value
from Session import (
  AuthenticatedSession,
  allow_session_mutation,
  authenticate_session,
  read_session_cookie
)

struct SaveInput do
  expected :: Option<Int>
  snapshot :: String
end

struct SaveBasis do
  project :: VisibleProject
  user :: String
  registry :: Int
  deletion :: Int
end

fn revision(value :: JsonValue) -> Option<Int>!String do
  case value do
    JsonNull -> Ok(None)
    JsonString(text) ->
      case String.to_int(text) do
        Some(number) when number > 0 && "#{number}" == text -> Ok(Some(number))
        _ -> Err("invalid_dashboard_save")
      end
    _ -> Err("invalid_dashboard_save")
  end
end

fn decode_save(raw :: String) -> SaveInput!String do
  let decoded = Result.map_err(parse_json_value(raw), fn _ -> "invalid_dashboard_save" end)?
  let (expected, snapshot) = case decoded do
    JsonObject([("expected_revision", expected), ("snapshot", snapshot)]) -> (expected, snapshot)
    JsonObject([("snapshot", snapshot), ("expected_revision", expected)]) -> (expected, snapshot)
    _ -> return Err("invalid_dashboard_save")
  end
  case snapshot do
    JsonObject(_) -> Ok(SaveInput {
      expected: revision(expected)?,
      snapshot: encode_json_value(snapshot)?
    })
    _ -> Err("invalid_dashboard_save")
  end
end

fn require_editor(conn :: borrow PgConn,
  session :: AuthenticatedSession,
  requested :: String) -> VisibleProject!String do
  let project = visible_project_scope(conn, session, requested)?
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project.id}"])?
  let rows = Pg.query(conn,
    "SELECT public.dashboard_user_can_edit($1::bigint, $2::uuid) AS allowed",
    ["#{project.id}", session.user_id])?
  case rows do
    [row] when Map.get(row, "allowed") == "t" -> Ok(project)
    _ -> Err("dashboard_edit_denied")
  end
end

fn capture_basis(conn :: borrow PgConn,
  access :: VisibleProject,
  user :: String) -> SaveBasis!String do
  let rows = Pg.query(conn,
    "SELECT * FROM public.dashboard_save_basis($1::bigint)",
    ["#{access.id}"])?
  case rows do
    [row] ->
      case Map.get(row, "decision") do
        "project_deleted" -> return Err("project_not_found")
        "exclude_records" -> ()
        _ -> return Err("dashboard_save_unavailable")
      end
      let registry = Option.ok_or(String.to_int(Map.get(row, "registry_epoch")),
        "dashboard_save_unavailable")?
      let deletion = Option.ok_or(String.to_int(Map.get(row, "deletion_epoch")),
        "dashboard_save_unavailable")?
      Ok(SaveBasis { project: access, user: user, registry: registry, deletion: deletion })
    _ -> Err("dashboard_save_unavailable")
  end
end

fn open_save(pool :: PoolHandle,
  request :: Request,
  origin :: String,
  token :: String,
  requested :: String) -> SaveBasis!String do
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
      let project = require_editor(conn, session, requested)?
      capture_basis(conn, project, session.user_id)
    end)
end

fn manual_changes(conn :: borrow PgConn,
  basis :: SaveBasis,
  expected :: Option<Int>,
  snapshot :: String) -> String!String do
  let head = case expected do
    Some(value) -> "#{value}"
    None -> ""
  end
  let rows = Pg.query(conn,
    """
    WITH documents AS (
      SELECT coalesce((SELECT snapshot FROM public.dashboard_revisions
        WHERE project_id = $1::bigint AND revision = nullif($2, '')::bigint), '{}'::jsonb) AS previous,
        $3::jsonb AS candidate
    ), old_specs AS (
      SELECT kind, spec->>'id' AS id, spec - 'validation' AS spec
      FROM documents CROSS JOIN (VALUES ('item', 'items'), ('page', 'pages')) AS kinds(kind, key)
      CROSS JOIN LATERAL jsonb_array_elements(previous->key) AS specs(spec)
    ), new_specs AS (
      SELECT kind, spec->>'id' AS id, spec - 'validation' AS spec
      FROM documents CROSS JOIN (VALUES ('item', 'items'), ('page', 'pages')) AS kinds(kind, key)
      CROSS JOIN LATERAL jsonb_array_elements(candidate->key) AS specs(spec)
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'op', (CASE WHEN old_specs.id IS NULL THEN 'add_' WHEN new_specs.id IS NULL THEN 'retire_' ELSE 'change_' END) || kind,
        kind, id, 'reason', 'Manual dashboard edit'
      ) ORDER BY kind, id), '[]'::jsonb)::text AS changes
      FROM old_specs FULL JOIN new_specs USING (kind, id)
      WHERE old_specs.spec IS DISTINCT FROM new_specs.spec
    """,
    ["#{basis.project.id}", head, snapshot])?
  case rows do
    [row] -> Ok(Map.get(row, "changes"))
    _ -> Err("dashboard_save_unavailable")
  end
end

fn authorize_publication(conn :: borrow PgConn,
  token :: String,
  basis :: SaveBasis,
  expected :: Option<Int>,
  snapshot :: String) -> String!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
  let project = require_editor(conn, session, "#{basis.project.id}")?
  if session.user_id != basis.user || project.org_id != basis.project.org_id do
    return Err("dashboard_edit_denied")
  end
  let rows = Pg.query(conn,
    "SELECT public.dashboard_lock_save_basis($1::bigint, $2::bigint, $3::bigint) AS locked",
    ["#{project.id}", "#{basis.registry}", "#{basis.deletion}"])?
  case rows do
    [row] when Map.get(row, "locked") == "t" -> manual_changes(conn, basis, expected, snapshot)
    _ -> Err("dashboard_save_authority_changed")
  end
end

fn failure(request :: Request, origin :: String, reason :: String) -> Response do
  let (status, code, message, fix) = case reason do
    "unauthenticated" -> (401, reason, "You are not signed in.", "Sign in and retry.")
    "csrf_mismatch" -> (403,
      reason,
      "The browser request could not be verified.",
      "Refresh the page and retry.")
    "dashboard_edit_denied" -> (403,
      reason,
      "You do not have permission to edit this dashboard.",
      "Ask a project editor.")
    "project_not_found" -> (404,
      reason,
      "The project was not found.",
      "Open a project listed in your session.")
    "invalid_dashboard_save" -> (400,
      reason,
      "The dashboard save request is invalid.",
      "Supply a snapshot and an expected_revision decimal string, or null when creating a dashboard.")
    "dashboard_save_too_large" -> (413,
      reason,
      "The dashboard save request exceeds 1 MiB.",
      "Reduce the snapshot size.")
    "dashboard_save_stale_head" -> (409,
      reason,
      "The dashboard changed during editing.",
      "Load the latest revision and retry.")
    "dashboard_save_authority_changed" -> (409,
      reason,
      "Project data changed during validation.",
      "Load the current dashboard and retry.")
    _ ->
      if (String.starts_with(reason, "dashboard_validation_shape ")
        || String.starts_with(reason, "dashboard_validation_references ")
        || String.starts_with(reason, "dashboard_validation_compilation "))
        && !String.starts_with(reason, "dashboard_validation_references registry")
        && !String.ends_with(reason, ": dashboard_save_catalog_unavailable") do
        (422, "dashboard_save_invalid_snapshot", "The dashboard did not pass validation.", reason)
      else
        (503, "dashboard_save_unavailable", "The dashboard could not be saved.", "Try again.")
      end
  end
  browser_error(request, origin, status, code, message, fix)
end

fn save(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  executor :: Option<QueryExecutor>,
  token :: String,
  requested :: String) -> Int!String do
  let basis = open_save(pool, request, origin, token, requested)?
  if Bytes.length(Request.body_bytes(request)) > 1048576 do
    return Err("dashboard_save_too_large")
  end
  let input = decode_save(Request.body(request))?
  let project = basis.project.id
  let org = basis.project.org_id
  let deletion = Result.map_err(read_project_deletions(pool, org, project),
    fn _ -> "dashboard_save_unavailable" end)?
  if deletion.epoch != basis.deletion do
    return Err("dashboard_save_authority_changed")
  end
  let now = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  let scope = QueryScope {
    project_id: project,
    registry_snapshot: basis.registry,
    deletion_epoch: basis.deletion
  }
  let deps = dashboard_save_dependencies(pool, org, deletion.journal, scope, executor)
  let candidate = DashboardSaveRequest {
    project_id: project,
    expected_head: input.expected,
    snapshot: input.snapshot,
    author: DashboardSaveActor.User,
    actor_id: basis.user,
    trigger: "manual_edit",
    summary: "Manual dashboard edit",
    suggested: 0
  }
  let refresh = DashboardRefreshBudget { interval_ms: 30000, query_ms: 1000 }
  let snapshot = validate_dashboard_save(candidate, now, refresh, deps)?
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let changes = authorize_publication(conn, token, basis, input.expected, snapshot)?
      publish_dashboard_save(conn, candidate, snapshot, changes)
    end)
end

fn respond(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  executor :: Option<QueryExecutor>) -> Response do
  case browser_post_rejection(request, origin) do
    Some(rejection) -> return rejection
    None -> ()
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(token) -> token
    None -> return failure(request, origin, "unauthenticated")
  end
  let requested = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(requested) == None do
    return failure(request, origin, "project_not_found")
  end
  case save(request, pool, origin, executor, token, requested) do
    Ok(revision) -> browser_response(request,
      origin,
      200,
      json { revision: "#{revision}" },
      %{"Content-Type" => "application/json"})
    Err(reason) -> failure(request, origin, reason)
  end
end

pub fn register_dashboard_save_route(router :: Router,
  pool :: PoolHandle,
  origin :: String,
  executor :: Option<QueryExecutor>) -> Router do
  HTTP.on_post(router,
    "/v1/projects/:project_id/dashboard",
    fn(request :: Request) -> respond(request, pool, origin, executor) end)
end
