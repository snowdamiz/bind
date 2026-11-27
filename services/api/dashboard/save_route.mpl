from AcceptedPatchWire import apply_dashboard_suggestion
from BrowserHttp import browser_error, browser_post_rejection, browser_response
from Dashboard.Revisions.Inverse import DashboardInverse
from Dashboard.Revisions.Revert import (
  DashboardRevert,
  prepare_dashboard_revert,
  publish_user_dashboard_revert
)
from DashboardLiveValidation import dashboard_save_dependencies
from DashboardSave import (
  DashboardSaveActor,
  DashboardSaveRequest,
  publish_dashboard_save,
  validate_dashboard_save
)
from DashboardValidation import DashboardRefreshBudget
from DeletionJournal import read_project_deletions
from LogsAccess import VisibleProject, logs_project_id, visible_project_scope
from PatchEvidence import PatchBase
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

type DashboardWrite do
  SaveDashboard
  RevertRevision
  DismissSuggestion
  AcceptSuggestion
end

type SuggestionPreparation do
  SuggestionReplay(Int)
  SuggestionDraft(String, String, String)
end

fn decimal_revision(text :: String) -> Option<Int> do
  let number = Option.unwrap_or(String.to_int(text), 0)
  if number > 0 && "#{number}" == text do
    Some(number)
  else
    None
  end
end

fn revision(value :: JsonValue) -> Option<Int>!String do
  case value do
    JsonNull -> Ok(None)
    JsonString(text) ->
      case decimal_revision(text) do
        Some(number) -> Ok(Some(number))
        _ -> Err("invalid_dashboard_save")
      end
    _ -> Err("invalid_dashboard_save")
  end
end

fn decode_revert(raw :: String) -> Int!String do
  let decoded = Result.map_err(parse_json_value(raw), fn _ -> "invalid_dashboard_revert" end)?
  case decoded do
    JsonObject([("expected_revision", JsonString(head))]) ->
      Option.ok_or(decimal_revision(head), "invalid_dashboard_revert")
    _ -> Err("invalid_dashboard_revert")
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

fn request_editor(conn :: borrow PgConn,
  request :: Request,
  origin :: String,
  token :: String,
  requested :: String) -> (VisibleProject, String)!String do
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
  Ok((project, session.user_id))
end

fn open_save(pool :: PoolHandle,
  request :: Request,
  origin :: String,
  token :: String,
  requested :: String) -> SaveBasis!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let (project, user) = request_editor(conn, request, origin, token, requested)?
      capture_basis(conn, project, user)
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

fn reauthorize_editor(conn :: borrow PgConn, token :: String, basis :: SaveBasis) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
  let project = require_editor(conn, session, "#{basis.project.id}")?
  if session.user_id != basis.user || project.org_id != basis.project.org_id do
    return Err("dashboard_edit_denied")
  end
  Ok(())
end

fn authorize_publication(conn :: borrow PgConn,
  token :: String,
  basis :: SaveBasis) -> Unit!String do
  reauthorize_editor(conn, token, basis)?
  let rows = Pg.query(conn,
    "SELECT public.dashboard_lock_save_basis($1::bigint, $2::bigint, $3::bigint) AS locked",
    ["#{basis.project.id}", "#{basis.registry}", "#{basis.deletion}"])?
  case rows do
    [row] when Map.get(row, "locked") == "t" -> Ok(())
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
    "invalid_suggestion_request" -> (400,
      reason,
      "The dismissal request is invalid.",
      "Send an empty JSON object.")
    "suggestion_not_found" -> (404,
      reason,
      "The suggestion was not found.",
      "Open the current suggestions inbox.")
    "suggestion_not_open" -> (409,
      reason,
      "This suggestion is no longer open.",
      "Refresh the suggestions inbox.")
    "invalid_suggestion_acceptance" -> (400,
      reason,
      "The acceptance request is invalid.",
      "Supply the expected_revision as a decimal string or null.")
    "suggestion_stale" -> (409,
      reason,
      "The suggestion cannot be applied to this dashboard revision.",
      "Refresh the suggestions inbox.")
    "invalid_dashboard_save" -> (400,
      reason,
      "The dashboard save request is invalid.",
      "Supply a snapshot and an expected_revision decimal string, or null when creating a dashboard.")
    "invalid_dashboard_revert" -> (400,
      reason,
      "The revert request is invalid.",
      "Supply the expected_revision as a decimal string.")
    "dashboard_revert_not_found" -> (404,
      reason,
      "The dashboard revision was not found.",
      "Reload the changelog and choose a revision.")
    "dashboard_revert_stale_head" -> (409,
      reason,
      "The dashboard changed during editing.",
      "Load the latest revision and retry.")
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
      if String.starts_with(reason, "dashboard_revert_conflict ") do
        (409,
          "dashboard_revert_conflict",
          "A later edit conflicts with this revert.",
          String.replace(reason, "dashboard_revert_conflict ", "Review the change at "))
      else if (String.starts_with(reason, "dashboard_validation_shape ")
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

fn validate_edit(pool :: PoolHandle,
  executor :: Option<QueryExecutor>,
  basis :: SaveBasis,
  candidate :: DashboardSaveRequest) -> String!String do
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
  let refresh = DashboardRefreshBudget { interval_ms: 30000, query_ms: 1000 }
  validate_dashboard_save(candidate, now, refresh, deps)
end

fn save(request :: Request,
  pool :: PoolHandle,
  executor :: Option<QueryExecutor>,
  token :: String,
  basis :: SaveBasis) -> Int!String do
  if Bytes.length(Request.body_bytes(request)) > 1048576 do
    return Err("dashboard_save_too_large")
  end
  let input = decode_save(Request.body(request))?
  let candidate = DashboardSaveRequest {
    project_id: basis.project.id,
    expected_head: input.expected,
    snapshot: input.snapshot,
    author: DashboardSaveActor.User,
    actor_id: basis.user,
    trigger: "manual_edit",
    summary: "Manual dashboard edit",
    suggested: 0
  }
  let snapshot = validate_edit(pool, executor, basis, candidate)?
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      authorize_publication(conn, token, basis)?
      let changes = manual_changes(conn, basis, input.expected, snapshot)?
      publish_dashboard_save(conn, candidate, snapshot, changes)
    end)
end

fn revert(request :: Request,
  pool :: PoolHandle,
  executor :: Option<QueryExecutor>,
  token :: String,
  basis :: SaveBasis,
  ip_header :: String) -> Int!String do
  let target_param = Option.unwrap_or(Request.param(request, "revision"), "")
  let target = Option.ok_or(decimal_revision(target_param), "dashboard_revert_not_found")?
  let head = decode_revert(Request.body(request))?
  let project = basis.project.id
  let action = DashboardRevert {
    project_id: project,
    expected_head: head,
    target_revision: target,
    actor_kind: "user",
    actor_id: basis.user
  }
  let inverse :: DashboardInverse = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project}"])?
      prepare_dashboard_revert(conn, action)
    end)?
  let candidate = DashboardSaveRequest {
    project_id: project,
    expected_head: Some(head),
    snapshot: inverse.snapshot,
    author: DashboardSaveActor.User,
    actor_id: basis.user,
    trigger: "revert",
    summary: "Reverted dashboard revision #{target}.",
    suggested: 0
  }
  let snapshot = validate_edit(pool, executor, basis, candidate)?
  let client = if ip_header == "" do
    ""
  else
    Option.unwrap_or(Request.header(request, ip_header), "")
  end
  let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      authorize_publication(conn, token, basis)?
      publish_user_dashboard_revert(conn, action, snapshot, inverse.changes, client, agent)
    end)
end

fn respond(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  executor :: Option<QueryExecutor>,
  write :: DashboardWrite,
  ip_header :: String) -> Response do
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
  case write_dashboard(request, pool, origin, executor, write, ip_header, token, requested) do
    Ok(body) -> browser_response(request,
      origin,
      200,
      body,
      %{"Content-Type" => "application/json"})
    Err(reason) -> failure(request, origin, reason)
  end
end

fn dismiss_suggestion(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  token :: String,
  requested :: String) -> Json!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let (project, user) = request_editor(conn, request, origin, token, requested)?
      let suggestion = suggestion_id(request)?
      if Bytes.length(Request.body_bytes(request)) > 64 do
        return Err("invalid_suggestion_request")
      end
      case parse_json_value(Request.body(request)) do
        Ok(JsonObject([])) -> ()
        _ -> return Err("invalid_suggestion_request")
      end
      let rows = Pg.query(conn,
        "SELECT public.dashboard_dismiss_suggestion($1::bigint, $2::uuid, $3::uuid) AS status",
        ["#{project.id}", user, suggestion])?
      case rows do
        [row] ->
          case Map.get(row, "status") do
            "dismissed" -> Ok(json { status: "dismissed" })
            "not_open" -> Err("suggestion_not_open")
            "not_found" -> Err("suggestion_not_found")
            _ -> Err("dashboard_save_unavailable")
          end
        _ -> Err("dashboard_save_unavailable")
      end
    end)
end

fn suggestion_id(request :: Request) -> String!String do
  let suggestion = Option.unwrap_or(Request.param(request, "suggestion"), "")
  if Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, suggestion) do
    Ok(suggestion)
  else
    Err("suggestion_not_found")
  end
end

fn suggestion_expected_head(request :: Request) -> Option<Int>!String do
  if Bytes.length(Request.body_bytes(request)) > 128 do
    return Err("invalid_suggestion_acceptance")
  end
  case parse_json_value(Request.body(request)) do
    Ok(JsonObject([("expected_revision", value)])) ->
      Result.map_err(revision(value), fn _ -> "invalid_suggestion_acceptance" end)
    _ -> Err("invalid_suggestion_acceptance")
  end
end

fn suggestion_failure(status :: String) -> String do
  case status do
    "not_found" -> "suggestion_not_found"
    "not_open" -> "suggestion_not_open"
    "stale_revision" -> "suggestion_stale"
    "stale_basis" -> "dashboard_save_authority_changed"
    _ -> "dashboard_save_unavailable"
  end
end

fn suggestion_revision(row :: Map<String, String>) -> Int!String do
  Option.ok_or(decimal_revision(Map.get(row, "revision")), "dashboard_save_unavailable")
end

fn load_suggestion(pool :: PoolHandle,
  basis :: SaveBasis,
  id :: String,
  head :: String) -> SuggestionPreparation!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [basis.project.org_id, "#{basis.project.id}"])?
      let rows = Pg.query(conn,
        """
      SELECT receipt->>'status' AS status, receipt->>'revision' AS revision,
        receipt->>'run' AS run, (receipt->'patch')::text AS patch, (receipt->'snapshot')::text AS snapshot
      FROM (SELECT public.dashboard_prepare_suggestion_acceptance($1::bigint, $2::uuid,
          $3::uuid, nullif($4, '')::bigint) AS receipt) AS prepared
      """,
        ["#{basis.project.id}", basis.user, id, head])?
      case rows do
        [row] ->
          let status = Map.get(row, "status")
          case status do
            "accepted" -> Ok(SuggestionReplay(suggestion_revision(row)?))
            "ready" -> Ok(SuggestionDraft(Map.get(row, "run"),
              Map.get(row, "patch"),
              Map.get(row, "snapshot")))
            _ -> Err(suggestion_failure(status))
          end
        _ -> Err("dashboard_save_unavailable")
      end
    end)
end

fn accept_suggestion(request :: Request,
  pool :: PoolHandle,
  executor :: Option<QueryExecutor>,
  token :: String,
  basis :: SaveBasis) -> Int!String do
  let id = suggestion_id(request)?
  let expected = suggestion_expected_head(request)?
  let base_revision = Option.map(expected, fn head -> "#{head}" end)
  let head = Option.unwrap_or(base_revision, "")
  let (run, patch, previous) = case load_suggestion(pool, basis, id, head)? do
    SuggestionReplay(saved) -> return Ok(saved)
    SuggestionDraft(run, patch, snapshot) -> (run, patch, snapshot)
  end
  let base = PatchBase {
    project_id: basis.project.id,
    run: run,
    revision: base_revision,
    snapshot: previous
  }
  let stored = Result.map_err(Json.parse(patch), fn _ -> "suggestion_stale" end)?
  let draft = Result.map_err(apply_dashboard_suggestion(base, stored),
    fn _ -> "suggestion_stale" end)?
  let candidate = DashboardSaveRequest {
    project_id: basis.project.id,
    expected_head: expected,
    snapshot: draft.snapshot,
    author: DashboardSaveActor.User,
    actor_id: basis.user,
    trigger: "suggestion_accepted",
    summary: "Accepted dashboard suggestion.",
    suggested: 0
  }
  let validated = validate_edit(pool, executor, basis, candidate)?
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      reauthorize_editor(conn, token, basis)?
      let rows = Pg.query(conn,
        """
      SELECT receipt->>'status' AS status, receipt->>'revision' AS revision
      FROM (SELECT public.dashboard_accept_suggestion($1::bigint, $2::uuid, $3::uuid, nullif($4, '')::bigint,
        $5::bigint, $6::bigint, $7::jsonb, $8::jsonb) AS receipt) AS published
      """,
        [
          "#{basis.project.id}",
          basis.user,
          id,
          head,
          "#{basis.registry}",
          "#{basis.deletion}",
          validated,
          draft.changes
        ])?
      case rows do
        [row] ->
          let status = Map.get(row, "status")
          if status == "accepted" do
            suggestion_revision(row)
          else
            Err(suggestion_failure(status))
          end
        _ -> Err("dashboard_save_unavailable")
      end
    end)
end

fn write_dashboard(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  executor :: Option<QueryExecutor>,
  write :: DashboardWrite,
  ip_header :: String,
  token :: String,
  requested :: String) -> Json!String do
  case write do
    DismissSuggestion -> dismiss_suggestion(request, pool, origin, token, requested)
    _ ->
      let basis = open_save(pool, request, origin, token, requested)?
      let revision = case write do
        RevertRevision -> revert(request, pool, executor, token, basis, ip_header)?
        AcceptSuggestion -> accept_suggestion(request, pool, executor, token, basis)?
        _ -> save(request, pool, executor, token, basis)?
      end
      Ok(json { revision: "#{revision}" })
  end
end

pub fn register_dashboard_write_routes(router :: Router,
  pool :: PoolHandle,
  origin :: String,
  executor :: Option<QueryExecutor>) -> Router do
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  router
    |> HTTP.on_post("/v1/projects/:project_id/dashboard",
      fn(request :: Request) -> respond(request,
        pool,
        origin,
        executor,
        SaveDashboard,
        ip_header) end)
    |> HTTP.on_post("/v1/projects/:project_id/dashboard/changelog/:revision/revert",
      fn(request :: Request) -> respond(request,
        pool,
        origin,
        executor,
        RevertRevision,
        ip_header) end)
    |> HTTP.on_post("/v1/projects/:project_id/dashboard/suggestions/:suggestion/dismiss",
      fn(request :: Request) -> respond(request,
        pool,
        origin,
        executor,
        DismissSuggestion,
        ip_header) end)
    |> HTTP.on_post("/v1/projects/:project_id/dashboard/suggestions/:suggestion/accept",
      fn(request :: Request) -> respond(request,
        pool,
        origin,
        executor,
        AcceptSuggestion,
        ip_header) end)
end
