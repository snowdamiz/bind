from BrowserHttp import browser_error, browser_post_rejection, browser_response
from Github.RepositoriesRoute import link_github_repositories_in
from GithubAppConnect import GithubAppConnectError, verify_github_app_connect
from GithubConnectState import (
  GithubConnectTarget,
  begin_github_connect,
  claim_github_connect,
  finish_github_connect_in_transaction
)
from LogsAccess import logs_project_id, visible_project_scope
from OauthForm import decode_query
from RecordJson import JsonValue, parse_json_value
from Session import allow_session_mutation, authenticate_session, read_session_cookie

struct GithubConnectSettings do
  slug :: String
  client_id :: String
  secret_file :: String
  app_origin :: String
end

fn connect_failure(request :: Request, origin :: String, reason :: String) -> Response do
  let (status, message, fix) = case reason do
    "unauthenticated" -> (401, "You are not signed in.", "Sign in at /login.")
    "csrf_mismatch" -> (403,
      "The GitHub request could not be verified.",
      "Refresh the page and try again.")
    "project_not_found" -> (404, "Project not found.", "Choose a project you can manage.")
    "github_connect_scope_denied" -> (403,
      "You cannot connect a repository to this project.",
      "Ask a project owner or admin to connect GitHub.")
    "invalid_github_connect_request" -> (400,
      "The GitHub connection request is invalid.",
      "Start a new connection from the project.")
    "github_connect_expired" -> (409,
      "This GitHub connection request is no longer active.",
      "Start a new connection from the project.")
    "github_installation_unavailable" -> (403,
      "This GitHub installation is unavailable for the project.",
      "Check your GitHub account and project settings.")
    "github_provider_unavailable" -> (502,
      "GitHub could not verify the installation.",
      "Start a new connection and try again.")
    _ -> (503, "GitHub connection is temporarily unavailable.", "Try again later.")
  end
  let code = if status == 503 do
    "github_connect_unavailable"
  else
    reason
  end
  browser_error(request, origin, status, code, message, fix)
end

fn start_connect(request :: Request,
  pool :: PoolHandle,
  config :: GithubConnectSettings) -> Response do
  let origin = config.app_origin
  case browser_post_rejection(request, origin) do
    Some(rejection) -> return rejection
    None -> ()
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return connect_failure(request, origin, "unauthenticated")
  end
  let requested = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(requested) == None do
    return connect_failure(request, origin, "project_not_found")
  end
  let result = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      if !allow_session_mutation(session,
        origin,
        Request.header(request, "Origin"),
        Request.header(request, "Content-Type"),
        Request.header(request, "X-CSRF-Token")) do
        return Err("csrf_mismatch")
      end
      let raw = Request.body(request)
      if Bytes.length(Bytes.from_utf8(raw)) > 256 do
        return Err("invalid_github_connect_request")
      end
      case parse_json_value(raw) do
        Ok(JsonObject([])) -> ()
        _ -> return Err("invalid_github_connect_request")
      end
      let scope = visible_project_scope(conn, session, requested)?
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{scope.id}"])?
      begin_github_connect(conn, scope.id, token)
    end)
  case result do
    Ok(state) ->
      let url = "https://github.com/apps/#{config.slug}/installations/new?state=#{state}"
      browser_response(request,
        origin,
        201,
        Json.encode(json { url: url }),
        %{"Content-Type" => "application/json"})
    Err(reason) -> connect_failure(request, origin, reason)
  end
end

fn callback_arg(request :: Request, name :: String, maximum :: Int) -> String!String do
  let reason = "invalid_github_connect_request"
  let encoded = Option.ok_or(Request.query(request, name), reason)?
  if Bytes.length(Bytes.from_utf8(encoded)) > maximum * 3 do
    return Err(reason)
  end
  Result.map_err(decode_query(encoded), fn _ -> reason end)
end

fn callback_args(request :: Request) -> (String, String, Int)!String do
  let reason = "invalid_github_connect_request"
  if Option.is_some(Request.query(request, "error")) do
    return Err(reason)
  end
  let state = callback_arg(request, "state", 64)?
  let code = callback_arg(request, "code", 1024)?
  let id = callback_arg(request, "installation_id", 19)?
  if !Regex.is_match(~r/\A[0-9a-f]{64}\z/, state)
    || !Regex.is_match(~r/\A[!-~]{1,1024}\z/, code)
    || !Regex.is_match(~r/\A[1-9][0-9]{0,18}\z/, id) do
    return Err(reason)
  end
  let installation = Option.ok_or(String.to_int(id), reason)?
  Ok((state, code, installation))
end

fn onboarding_path(conn :: borrow PgConn,
  target :: GithubConnectTarget,
  page :: String) -> String!String do
  let rows = Pg.query(conn,
    """
      SELECT organization.slug AS org_slug, project.slug AS project_slug
      FROM public.projects AS project JOIN public.organizations AS organization ON organization.id = project.org_id
      WHERE (project.id, organization.id) = ($1::bigint, $2::uuid)
      """,
    ["#{target.project_id}", target.org_id])?
  case rows do
    [row] -> Ok("/#{Map.get(row, "org_slug")}/#{Map.get(row, "project_slug")}/onboarding/#{page}")
    _ -> Err("project_not_found")
  end
end

fn complete_connect(pool :: PoolHandle,
  token :: String,
  config :: GithubConnectSettings,
  request :: Request,
  state :: String,
  code :: String,
  installation :: Int) -> String!String do
  let target = Option.ok_or(claim_github_connect(pool, token, state)?, "github_connect_expired")?
  let verified = case verify_github_app_connect(config.client_id,
    config.secret_file,
    code,
    installation) do
    Ok(connection) -> connection
    Err(InstallationNotAccessible) -> return Err("github_installation_unavailable")
    Err(AppCredentialUnavailable) -> return Err("github_connect_unavailable")
    Err(_) -> return Err("github_provider_unavailable")
  end
  let repositories = for repo in verified.repositories do
    json {
      repo_id: "#{repo.id}",
      default_ref: "refs/heads/#{repo.default_branch}",
      full_name: repo.full_name,
      private: repo.private
    }
  end
  let repository_subset = Json.parse("["
    <> String.join(List.map(repositories, Json.encode), ",")
    <> "]")?
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  let client = if ip_header == "" do
    ""
  else
    Option.unwrap_or(Request.header(request, ip_header), "")
  end
  let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
  let destination = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      if !finish_github_connect_in_transaction(conn,
        token,
        state,
        verified.installation_id,
        repository_subset)? do
        return Err("github_connect_expired")
      end
      case verified.repositories do
        [repo] ->
          let _ = link_github_repositories_in(conn,
            target.project_id,
            verified.installation_id,
            [repo.id],
            client,
            agent)?
          onboarding_path(conn, target, "install")
        _ ->
          let path = onboarding_path(conn, target, "repo")?
          Ok("#{path}?installation_id=#{verified.installation_id}")
      end
    end)?
  Ok("#{config.app_origin}#{destination}")
end

fn finish_connect(request :: Request,
  pool :: PoolHandle,
  config :: GithubConnectSettings) -> Response do
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return connect_failure(request, config.app_origin, "unauthenticated")
  end
  let (state, code, installation) = case callback_args(request) do
    Ok(args) -> args
    Err(reason) -> return connect_failure(request, config.app_origin, reason)
  end
  case complete_connect(pool, token, config, request, state, code, installation) do
    Ok(url) ->
      HTTP.response_with_headers(303,
        "",
        %{"Location" => url, "Cache-Control" => "no-store", "Referrer-Policy" => "no-referrer"})
    Err(reason) -> connect_failure(request, config.app_origin, reason)
  end
end

pub fn register_github_connect(router :: Router,
  pool :: PoolHandle,
  app_origin :: String) -> Router!String do
  let slug = Env.get("BIND_GITHUB_APP_SLUG", "")
  if slug == "" do
    return Ok(router)
  end
  let client_id = Env.get("BIND_GITHUB_APP_CLIENT_ID", "")
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if !Regex.is_match(~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, slug)
    || String.length(slug) > 128
    || !Regex.is_match(~r/\A[A-Za-z0-9_-]{1,128}\z/, client_id)
    || !String.starts_with(directory, "/") do
    return Err("invalid GitHub App connection configuration")
  end
  let secret_file = "#{directory}/github_app_client_secret"
  let first = Result.map_err(File.read_bytes(secret_file, 0, 1),
    fn _ -> "GitHub App client credential is unavailable" end)?
  if Bytes.length(first) == 0 do
    return Err("GitHub App client credential is empty")
  end
  let config = GithubConnectSettings {
    slug: slug,
    client_id: client_id,
    secret_file: secret_file,
    app_origin: app_origin
  }
  Ok(router
    |> HTTP.on_post("/v1/projects/:project_id/github/connect",
      fn(request :: Request) -> start_connect(request, pool, config) end)
    |> HTTP.on_get("/v1/github/connect/callback",
      fn(request :: Request) -> finish_connect(request, pool, config) end))
end
