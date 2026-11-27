from Alerts.Execution import SaveError, validate_execution
from Alerts.Spec import decode_rule, lookup, object, rule_id
from BrowserHttp import browser_error, browser_post_rejection, browser_response
from LogsAccess import VisibleProject, logs_project_id, visible_project_scope
from QueryExecution import QueryExecutor, QueryScope
from RecordJson import JsonValue, parse_json_value
from Session import allow_session_mutation, authenticate_session, matches_app_origin, read_session_cookie

struct Access do
  project :: VisibleProject
  user :: String
  scope :: QueryScope
end

struct AlertSaveInput do
  expected :: String
  candidate :: Option<JsonValue>
end

type Operation do
  ListRules
  GetRule
  GetVersion
  CreateRule
  UpdateRule
  DeleteRule
end

fn reading(operation :: Operation) -> Bool do
  case operation do
    ListRules -> true
    GetRule -> true
    GetVersion -> true
    _ -> false
  end
end

fn version_number(version :: String) -> Bool do
  case String.to_int(version) do
    Some(number) -> number > 0 && "#{number}" == version
    None -> false
  end
end

fn expected_version(value :: Option<JsonValue>) -> String!String do
  case value do
    Some(JsonString(token)) when version_number(token) -> Ok(token)
    _ -> Err("Supply expected_version as a positive decimal string.")
  end
end

fn decode_input(raw :: String, operation :: Operation) -> AlertSaveInput!String do
  let value = parse_json_value(raw)?
  case operation do
    CreateRule ->
      let fields = object(value, ["expected_version", "spec"])?
      let candidate = Option.ok_or(lookup(fields, "spec"), "Supply a rule spec.")?
      if lookup(fields, "expected_version") != Some(JsonNull) do
        return Err("Use expected_version null when creating a rule.")
      end
      Ok(AlertSaveInput { expected: "", candidate: Some(candidate) })
    UpdateRule ->
      let fields = object(value, ["expected_version", "spec"])?
      let candidate = Option.ok_or(lookup(fields, "spec"), "Supply a rule spec.")?
      Ok(AlertSaveInput { expected: expected_version(lookup(fields, "expected_version"))?,
        candidate: Some(candidate) })
    _ ->
      let fields = object(value, ["expected_version"])?
      Ok(AlertSaveInput { expected: expected_version(lookup(fields, "expected_version"))?, candidate: None })
  end
end

fn access(conn :: borrow PgConn, token :: String, project_id :: String,
  mutation :: Bool, request :: Request, origin :: String) -> Access!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
  if mutation && !allow_session_mutation(session, origin, Request.header(request, "Origin"),
    Request.header(request, "Content-Type"), Request.header(request, "X-CSRF-Token")) do
    return Err("csrf_mismatch")
  end
  let project = visible_project_scope(conn, session, project_id)?
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", [project_id])?
  if mutation do
    let allowed = Pg.query(conn, "SELECT public.dashboard_user_can_edit($1::bigint, $2::uuid) AS allowed",
      [project_id, session.user_id])?
    case allowed do
      [row] when Map.get(row, "allowed") == "t" -> ()
      _ -> return Err("alert_edit_denied")
    end
  end
  let basis = Pg.query(conn, "SELECT * FROM public.dashboard_save_basis($1::bigint)", [project_id])?
  case basis do
    [row] ->
      case Map.get(row, "decision") do
        "project_deleted" -> return Err("project_not_found")
        "exclude_records" -> ()
        _ -> return Err("alert_unavailable")
      end
      let registry = Option.ok_or(String.to_int(Map.get(row, "registry_epoch")), "alert_unavailable")?
      let deletion = Option.ok_or(String.to_int(Map.get(row, "deletion_epoch")), "alert_unavailable")?
      let scope = QueryScope { project_id: project.id, registry_snapshot: registry, deletion_epoch: deletion }
      Ok(Access { project: project, user: session.user_id, scope: scope })
    _ -> Err("alert_unavailable")
  end
end

fn reply_body(rows :: List<Map<String, String>>) -> String!String do
  case rows do
    [row] -> Ok(Map.get(row, "body"))
    _ -> Err("alert_not_found")
  end
end

fn read_rules(conn :: borrow PgConn, project :: String, id :: String,
  version :: String, operation :: Operation) -> String!String do
  case operation do
    ListRules ->
      reply_body(Pg.query(conn,
        """
        SELECT jsonb_build_object('rules', coalesce(jsonb_agg(
          jsonb_build_object('version', v.version::text, 'spec', v.spec, 'validation', v.validation)
          ORDER BY r.id), '[]'::jsonb))::text AS body
        FROM public.alert_rules AS r
        JOIN public.alert_rule_versions AS v ON (v.project_id, v.rule_id, v.version) =
          (r.project_id, r.id, r.head_version)
        WHERE r.project_id = $1::bigint AND v.spec IS NOT NULL
        """, [project])?)
    _ ->
      reply_body(Pg.query(conn,
        """
        SELECT jsonb_build_object('version', v.version::text, 'spec', v.spec, 'validation', v.validation,
          'created_at', v.created_at, 'actor_user_id', v.actor_user_id)::text AS body
        FROM public.alert_rules AS r
        JOIN public.alert_rule_versions AS v ON (v.project_id, v.rule_id) = (r.project_id, r.id)
        WHERE (r.project_id, r.id) = ($1::bigint, $2)
          AND v.version = coalesce(nullif($3, '')::bigint, r.head_version)
          AND ($3 <> '' OR v.spec IS NOT NULL)
        """, [project, id, version])?)
  end
end

fn head_origin(conn :: borrow PgConn, project :: String, id :: String, expected :: String) -> String!String do
  let head = Pg.query(conn,
    """
    SELECT r.head_version::text AS head, (v.spec IS NULL) AS deleted,
      v.spec #>> '{ownership,origin}' AS origin
    FROM public.alert_rules AS r
    JOIN public.alert_rule_versions AS v ON (v.project_id, v.rule_id, v.version) =
      (r.project_id, r.id, r.head_version)
    WHERE (r.project_id, r.id) = ($1::bigint, $2)
    """, [project, id])?
  case head do
    [] when expected == "" -> Ok("user")
    [row] when Map.get(row, "head") != expected -> Err("alert_head_conflict")
    [row] when Map.get(row, "deleted") != "t" ->
      Ok(if Map.get(row, "origin") == "system" do "system" else "user" end)
    _ -> Err("alert_not_found")
  end
end

fn failure(request :: Request, origin :: String, code :: String) -> Response do
  let (status, reason, message, fix) = case code do
    "unauthenticated" -> (401, code, "You are not signed in.", "Sign in and retry.")
    "origin_mismatch" -> (403, code, "The origin differs from the Bind web app.", "Use the app origin.")
    "csrf_mismatch" -> (403, code, "The browser request could not be verified.", "Refresh and retry.")
    "project_not_found" -> (404, code, "The project was not found.", "Open a project listed in your session.")
    "alert_not_found" -> (404, code, "The alert rule or version was not found.", "Check the rule ID and version.")
    "alert_edit_denied" -> (403, code, "You cannot edit alerts for this project.", "Ask a project editor.")
    "alert_head_conflict" -> (409, code, "The alert rule head changed.", "Reload the rule before saving.")
    "alert_authority_changed" -> (409, code, "The rule's validation context changed.", "Reload and validate the rule again.")
    "alert_quota_protected" -> (409, code, "Quota rules must remain quota rules.", "Edit the quota thresholds.")
    "alert_limit_reached" -> (409, code, "The project reached an alert rule limit.", "Remove a rule or use a rollup query.")
    _ -> (503, "alert_unavailable", "The alert rule service is temporarily unavailable.", "Try again.")
  end
  browser_error(request, origin, status, reason, message, fix)
end

fn success(request :: Request, origin :: String, status :: Int, body :: String) -> Response do
  browser_response(request, origin, status, body, %{"Content-Type" => "application/json"})
end

fn publish(conn :: borrow PgConn, basis :: Access, id :: String, input :: AlertSaveInput,
  spec :: String, validation :: String) -> String!String do
  let rows = Pg.query(conn,
    """
    SELECT public.alert_publish_rule($1::bigint, $2, nullif($3, '')::bigint,
      nullif($4, '')::jsonb, nullif($5, '')::jsonb, $6::uuid, $7::bigint, $8::bigint) AS outcome
    """, ["#{basis.project.id}", id, input.expected, spec, validation, basis.user,
      "#{basis.scope.registry_snapshot}", "#{basis.scope.deletion_epoch}"])?
  case rows do
    [row] ->
      let outcome = Map.get(row, "outcome")
      if version_number(outcome) do Ok(outcome) else Err(outcome) end
    _ -> Err("alert_unavailable")
  end
end

fn mutate(request :: Request, pool :: PoolHandle, origin :: String, executor :: Option<QueryExecutor>,
  token :: String, project :: String, id :: String, operation :: Operation) -> Response do
  let raw = Request.body(request)
  if Bytes.length(Bytes.from_utf8(raw)) > 48_000 do
    return browser_error(request, origin, 413, "alert_rule_too_large",
      "The alert rule exceeds the size limit.", "Send at most 48000 bytes.")
  end
  let input = case decode_input(raw, operation) do
    Ok(input) -> input
    Err(reason) -> return browser_error(request, origin, 400, "invalid_alert_request",
      "The alert request is invalid.", reason)
  end
  let id = case operation do
    CreateRule ->
      case input.candidate do
        Some(JsonObject(fields)) ->
          case lookup(fields, "id") do
            Some(JsonString(value)) -> value
            _ -> ""
          end
        _ -> ""
      end
    _ -> id
  end
  if !rule_id(id) do
    return browser_error(request, origin, 400, "invalid_alert_request",
      "The alert rule ID is invalid.", "Use an alr_ identifier.")
  end
  let (basis, rule_origin) = case Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let basis = access(conn, token, project, true, request, origin)?
    let rule_origin = head_origin(conn, project, id, input.expected)?
    Ok((basis, rule_origin))
  end) do
    Ok(basis) -> basis
    Err(error) -> return failure(request, origin, error)
  end
  let (stored, evidence) = case input.candidate do
    None -> ("", "")
    Some(candidate) ->
      let now_ns = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
      let rule = case decode_rule(candidate, id, now_ns, rule_origin) do
        Ok(rule) -> rule
        Err(reason) -> return browser_error(request, origin, 422, "invalid_alert_rule",
          "The alert rule failed validation.", reason)
      end
      case validate_execution(pool, executor, basis.project.org_id, basis.scope, rule, now_ns) do
        Ok(evidence) -> (rule.document, evidence)
        Err(SaveError.InvalidRule(reason)) -> return browser_error(request, origin, 422, "invalid_alert_rule",
          "The alert query failed validation.", reason)
        Err(SaveError.QueryUnavailable) -> return failure(request, origin, "alert_unavailable")
      end
  end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let current = access(conn, token, project, true, request, origin)?
    if current.user != basis.user || current.project.org_id != basis.project.org_id do
      return Err("alert_edit_denied")
    end
    publish(conn, basis, id, input, stored, evidence)
  end)
  case result do
    Ok(version) ->
      let status = case operation do CreateRule -> 201; _ -> 200 end
      success(request, origin, status, json { id: id, version: version })
    Err(error) -> failure(request, origin, error)
  end
end

fn respond(request :: Request, pool :: PoolHandle, origin :: String,
  executor :: Option<QueryExecutor>, operation :: Operation) -> Response do
  let read = reading(operation)
  if read do
    let request_origin = Request.header(request, "Origin")
    if request_origin != None && !matches_app_origin(origin, request_origin) do
      return failure(request, origin, "origin_mismatch")
    end
  else
    case browser_post_rejection(request, origin) do
      Some(rejection) -> return rejection
      None -> ()
    end
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(token) -> token
    _ -> return failure(request, origin, "unauthenticated")
  end
  let project = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(project) == None do
    return failure(request, origin, "project_not_found")
  end
  let id = Option.unwrap_or(Request.param(request, "rule_id"), "")
  if id != "" && !rule_id(id) do
    return failure(request, origin, "alert_not_found")
  end
  if !read do
    return mutate(request, pool, origin, executor, token, project, id, operation)
  end
  let version = case operation do
    GetVersion ->
      let token = Option.unwrap_or(Request.param(request, "version"), "")
      if !version_number(token) do return failure(request, origin, "alert_not_found") end
      token
    _ -> ""
  end
  case Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = access(conn, token, project, false, request, origin)?
    read_rules(conn, project, id, version, operation)
  end) do
    Ok(body) -> success(request, origin, 200, body)
    Err(error) -> failure(request, origin, error)
  end
end

pub fn register_alert_routes(router :: Router, pool :: PoolHandle, origin :: String,
  executor :: Option<QueryExecutor>) -> Router do
  let path = "/v1/projects/:project_id/alerts/rules"
  let rule = path <> "/:rule_id"
  router
    |> HTTP.on_get(path, fn request -> respond(request, pool, origin, executor, Operation.ListRules) end)
    |> HTTP.on_post(path, fn request -> respond(request, pool, origin, executor, Operation.CreateRule) end)
    |> HTTP.on_get(rule, fn request -> respond(request, pool, origin, executor, Operation.GetRule) end)
    |> HTTP.on_post(rule, fn request -> respond(request, pool, origin, executor, Operation.UpdateRule) end)
    |> HTTP.on_delete(rule, fn request -> respond(request, pool, origin, executor, Operation.DeleteRule) end)
    |> HTTP.on_get(rule <> "/versions/:version",
      fn request -> respond(request, pool, origin, executor, Operation.GetVersion) end)
end
