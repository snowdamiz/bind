from Projects import (
  AuditActor,
  KeySpec,
  authorize_org,
  create_env,
  create_org,
  create_project,
  delete_env,
  issue_key,
  list_envs,
  list_keys,
  manage_project,
  request_project_deletion,
  revoke_key,
  rotate_key
)
from Session import (
  AuthenticatedSession,
  allow_session_mutation,
  authenticate_session,
  read_session_cookie
)

pub struct ProjectRoutesConfig do
  app_origin :: String
  public_daily_byte_cap :: Int
  client_address :: Fun(Request) -> Option<String>
  respond :: Fun(Request, Int, String) -> Response
end

type ProjectRoute do
  Onboard
  CreateOrg
  CreateProject
  RequestDeletion
  ListEnvs
  CreateEnv
  DeleteEnv
  ListKeys
  IssueKey
  RotateKey
  RevokeKey
end

fn input<T>(result :: Result<T, String>) -> T!String do
  Result.map_err(result, fn _ -> "invalid_request" end)
end

fn field(body :: Json, name :: String) -> String!String do
  let value = input(Json.object_get(body, name))?
  input(Json.as_string(value))
end

fn valid_name(value :: String) -> Bool do
  let length = String.length(value)
  length > 0
    && length <= 128
    && String.trim(value) != ""
    && !Regex.is_match(~r/[\x00-\x1f\x7f]/, value)
end

fn slug_and_name(body :: Json, organization :: Bool) -> (String, String)!String do
  let slug = field(body, "slug")?
  let name = field(body, "name")?
  let reserved = if organization do
    slug == "login" || slug == "new" || slug == "account"
  else
    slug == "settings"
  end
  if reserved
    || String.length(slug) > 63
    || !Regex.is_match(~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, slug)
    || !valid_name(name) do
    return Err("invalid_slug_or_name")
  end
  Ok((slug, name))
end

fn required_param(request :: Request, name :: String) -> String!String do
  Option.ok_or(Request.param(request, name), "invalid_request")
end

fn org_param(request :: Request) -> String!String do
  let id = required_param(request, "org_id")?
  if Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, id) do
    Ok(id)
  else
    Err("invalid_org_id")
  end
end

fn project_param(request :: Request) -> String!String do
  let id = required_param(request, "project_id")?
  case String.to_int(id) do
    Some(value) when value > 0 && value <= 4_294_967_295 && "#{value}" == id -> Ok(id)
    _ -> Err("invalid_project_id")
  end
end

fn key_param(request :: Request) -> String!String do
  let id = required_param(request, "key_id")?
  if Regex.is_match(~r/\A[0-9A-Za-z]{8}\z/, id) do
    Ok(id)
  else
    Err("invalid_key_id")
  end
end

fn env_name(name :: String) -> String!String do
  if Regex.is_match(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z/, name) do
    Ok(name)
  else
    Err("invalid_environment_name")
  end
end

fn request_id(body :: Json) -> String!String do
  let id = field(body, "request_id")?
  if Regex.is_match(~r/\A[0-9A-Za-z_-]{1,128}\z/, id) do
    Ok(id)
  else
    Err("invalid_request_id")
  end
end

fn request_body(request :: Request) -> Json!String do
  let text = Request.body(request)
  if !String.starts_with(String.trim_start(text), "{") do
    return Err("invalid_request")
  end
  input(Json.parse(text))
end

fn server_key() -> KeySpec do
  KeySpec { key_type: "server", env: "", service_name: "", daily_byte_cap: "" }
end

fn public_key(env :: String, service_name :: String, cap :: Int) -> KeySpec!String do
  let name = env_name(env)?
  if !valid_name(service_name) do
    return Err("invalid_service_name")
  end
  if cap <= 0 do
    return Err("invalid_public_cap_configuration")
  end
  Ok(KeySpec {
    key_type: "public",
    env: name,
    service_name: service_name,
    daily_byte_cap: "#{cap}"
  })
end

fn onboard(conn :: borrow PgConn,
  principal :: AuditActor,
  body :: Json,
  cap :: Int) -> Json!String do
  let org = input(Json.object_get(body, "org"))?
  let project = input(Json.object_get(body, "project"))?
  let (org_slug, org_name) = slug_and_name(org, true)?
  let (project_slug, project_name) = slug_and_name(project, false)?
  let env = field(body, "env")?
  let service_name = field(body, "service")?
  let spec = public_key(env, service_name, cap)?
  let (org_id, org_dto) = create_org(conn, principal, org_slug, org_name)?
  let (project_id, project_dto) = create_project(conn,
    principal,
    org_id,
    project_slug,
    project_name)?
  manage_project(conn, org_id, project_id)?
  create_env(conn, principal, org_id, project_id, env)?
  let server = issue_key(conn, principal, org_id, project_id, server_key(), "")?
  let device = issue_key(conn, principal, org_id, project_id, spec, "")?
  Ok(json {
    org: org_dto,
    project: project_dto,
    env: env,
    keys: json { server: server, public: device }
  })
end

fn spec_from_body(body :: Json, cap :: Int) -> KeySpec!String do
  let kind = field(body, "kind")?
  case kind do
    "server" -> Ok(server_key())
    "public" ->
      let env = field(body, "env")?
      let service_name = field(body, "service")?
      public_key(env, service_name, cap)
    _ -> Err("invalid_key_kind")
  end
end

fn dispatch_project(conn :: borrow PgConn,
  config :: ProjectRoutesConfig,
  operation :: ProjectRoute,
  request :: Request,
  session :: AuthenticatedSession,
  principal :: AuditActor) -> (Int, String)!String do
  let org_id = org_param(request)?
  authorize_org(conn, org_id, session.user_id)?
  case operation do
    CreateProject ->
      let (slug, name) = slug_and_name(request_body(request)?, false)?
      let (_, body) = create_project(conn, principal, org_id, slug, name)?
      Ok((201, Json.encode(body)))
    _ ->
      let project_id = project_param(request)?
      manage_project(conn, org_id, project_id)?
      case operation do
        RequestDeletion ->
          if Bytes.length(Request.body_bytes(request)) > 2048 do
            return Err("invalid_deletion_request")
          end
          let receipt = request_project_deletion(conn,
            principal,
            project_id,
            session.authenticated_at,
            Request.body(request))?
          Ok((202, Json.encode(receipt)))
        ListEnvs ->
          let found = list_envs(conn, project_id)?
          Ok((200, Json.encode(json { environments: found })))
        CreateEnv ->
          let name = env_name(field(request_body(request)?, "name")?)?
          create_env(conn, principal, org_id, project_id, name)?
          Ok((201, Json.encode(json { name: name })))
        DeleteEnv ->
          let _ = request_body(request)?
          let name = env_name(required_param(request, "env")?)?
          delete_env(conn, principal, org_id, project_id, name)?
          Ok((204, ""))
        ListKeys ->
          let found = list_keys(conn, project_id)?
          Ok((200, Json.encode(json { keys: found })))
        IssueKey ->
          let body = request_body(request)?
          let spec = spec_from_body(body, config.public_daily_byte_cap)?
          let key = issue_key(conn, principal, org_id, project_id, spec, request_id(body)?)?
          Ok((201, Json.encode(key)))
        RotateKey ->
          let id = key_param(request)?
          let replay = request_id(request_body(request)?)?
          let key = rotate_key(conn,
            principal,
            org_id,
            project_id,
            id,
            replay,
            session.authenticated_at)?
          Ok((201, Json.encode(key)))
        RevokeKey ->
          let _ = request_body(request)?
          revoke_key(conn, principal, org_id, project_id, key_param(request)?)?
          Ok((204, ""))
        _ -> Err("invalid_route")
      end
  end
end

fn dispatch(conn :: borrow PgConn,
  config :: ProjectRoutesConfig,
  operation :: ProjectRoute,
  request :: Request,
  token :: String) -> (Int, String)!String do
  let current = authenticate_session(conn, token)?
  let session = Option.ok_or(current, "authentication_required")?
  if Request.method(request) != "GET"
    && !allow_session_mutation(session,
      config.app_origin,
      Request.header(request, "Origin"),
      Request.header(request, "Content-Type"),
      Request.header(request, "X-CSRF-Token")) do
    return Err("csrf_rejected")
  end
  let principal = AuditActor {
    user_id: session.user_id,
    address: Option.unwrap_or(config.client_address(request), ""),
    user_agent: Option.unwrap_or(Request.header(request, "User-Agent"), "")
  }
  case operation do
    Onboard ->
      let body = onboard(conn, principal, request_body(request)?, config.public_daily_byte_cap)?
      Ok((201, Json.encode(body)))
    CreateOrg ->
      let (slug, name) = slug_and_name(request_body(request)?, true)?
      let (_, body) = create_org(conn, principal, slug, name)?
      Ok((201, Json.encode(body)))
    _ -> dispatch_project(conn, config, operation, request, session, principal)
  end
end

fn error_response(error :: String) -> (Int, String) do
  let (status, code, message, fix) = case error do
    "authentication_required" -> (401,
      error,
      "Sign in to continue.",
      "Sign in and retry the request.")
    "csrf_rejected" -> (403,
      error,
      "The browser request could not be verified.",
      "Refresh the page and retry.")
    "project_access_denied" -> (403,
      error,
      "This action requires an organization owner or admin.",
      "Ask an owner or admin to make the change.")
    "step_up_required" -> (403,
      error,
      "Rotating a key requires a recent sign-in.",
      "Sign in again and retry the rotation.")
    "deletion_owner_required" -> (403,
      error,
      "Only an organization owner can delete a project.",
      "Ask an owner to make the request.")
    "deletion_step_up_required" -> (403,
      error,
      "Deleting a project requires a recent sign-in.",
      "Sign in again and retry the request.")
    "invalid_deletion_request" -> (400,
      error,
      "The project deletion request is invalid.",
      "Send a JSON object containing a request_id UUID.")
    "deletion_request_conflict" -> (409,
      error,
      "This request ID is already in use.",
      "Use a new UUID for the project deletion request.")
    "resource_not_found" -> (404,
      error,
      "The requested resource was not found.",
      "Check the organization, project or resource ID.")
    "slug_taken" -> (409,
      error,
      "That slug is already in use.",
      "Choose another slug or open the existing resource.")
    "environment_exists" -> (409,
      error,
      "That environment already exists.",
      "Use the existing environment or choose another name.")
    "environment_has_keys" -> (409,
      error,
      "Ingest key history references this environment.",
      "Keep this environment to preserve the key history.")
    "key_request_already_applied" -> (409,
      error,
      "This key change has already been applied.",
      "Refresh the key list to see the current state.")
    "key_already_active" -> (409,
      error,
      "An ingest key of this kind is already active.",
      "Rotate the existing key to create a replacement.")
    "key_slots_full" -> (409,
      error,
      "Both ingest key slots are in use.",
      "Revoke an unused key before rotating again.")
    "environment_unknown" -> (400,
      error,
      "The environment does not exist in this project.",
      "Create the environment before issuing a key.")
    "invalid_slug_or_name" -> (400,
      error,
      "The name or slug is invalid.",
      "Use a name and an available lowercase slug with letters, digits or hyphens.")
    "invalid_project_id" -> (400,
      error,
      "The project ID is invalid.",
      "Use the decimal project ID from the session response.")
    "invalid_org_id" -> (400,
      error,
      "The organization ID is invalid.",
      "Use the organization UUID from the session response.")
    "invalid_key_id" -> (400,
      error,
      "The ingest key ID is invalid.",
      "Use the eight-character ID from the key list.")
    "invalid_environment_name" -> (400,
      error,
      "The environment name is invalid.",
      "Use letters, digits, periods, underscores or hyphens, starting with a letter or digit.")
    "invalid_service_name" -> (400,
      error,
      "The service name is invalid.",
      "Supply the nonempty service used by the SDK.")
    "invalid_request_id" -> (400,
      error,
      "The request ID is invalid.",
      "Supply a unique request ID using letters, digits, underscores or hyphens.")
    "invalid_key_kind" -> (400, error, "The key kind is invalid.", "Specify server or public.")
    "invalid_request" -> (400,
      error,
      "The JSON request is invalid.",
      "Check the body and required fields.")
    _ -> (503,
      "projects_unavailable",
      "The project service is unavailable.",
      "Retry after a moment.")
  end
  (status, Json.encode(json { error: json { code: code, message: message, fix: fix } }))
end

fn handler(pool :: PoolHandle,
  config :: ProjectRoutesConfig,
  operation :: ProjectRoute) -> Fun(Request) -> Response do
  fn(request :: Request) do
    let (status, body) = case read_session_cookie(Request.header(request, "Cookie")) do
      None -> error_response("authentication_required")
      Some(token) ->
        let result = Repo.transaction(pool,
          fn(conn :: borrow PgConn) do dispatch(conn, config, operation, request, token) end)
        case result do
          Ok(result) -> result
          Err(error) -> error_response(error)
        end
    end
    config.respond(request, status, body)
  end
end

pub fn register_project_routes(router :: Router,
  pool :: PoolHandle,
  config :: ProjectRoutesConfig) -> Router do
  let org = "/v1/orgs/:org_id"
  let projects = org <> "/projects"
  let project = projects <> "/:project_id"
  let envs = project <> "/environments"
  let keys = project <> "/ingest-keys"
  router
    |> HTTP.on_post("/v1/onboarding", handler(pool, config, Onboard))
    |> HTTP.on_post("/v1/orgs", handler(pool, config, CreateOrg))
    |> HTTP.on_post(projects, handler(pool, config, CreateProject))
    |> HTTP.on_post(project <> "/deletion-requests", handler(pool, config, RequestDeletion))
    |> HTTP.on_get(envs, handler(pool, config, ListEnvs))
    |> HTTP.on_post(envs, handler(pool, config, CreateEnv))
    |> HTTP.on_delete(envs <> "/:env", handler(pool, config, DeleteEnv))
    |> HTTP.on_get(keys, handler(pool, config, ListKeys))
    |> HTTP.on_post(keys, handler(pool, config, IssueKey))
    |> HTTP.on_post(keys <> "/:key_id/rotate", handler(pool, config, RotateKey))
    |> HTTP.on_delete(keys <> "/:key_id", handler(pool, config, RevokeKey))
end
