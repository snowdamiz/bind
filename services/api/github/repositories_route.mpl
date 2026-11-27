from BrowserHttp import browser_error, browser_post_rejection, browser_response
from LogsAccess import logs_project_id, visible_project_scope
from RecordJson import JsonValue, parse_json_value
from Session import allow_session_mutation, authenticate_session, matches_app_origin, read_session_cookie

fn github_id(value :: String) -> Int!String do
  case String.to_int(value) do
    Some(id) when id > 0 && "#{id}" == value -> Ok(id)
    _ -> Err("invalid_github_repository_request")
  end
end

fn selection(body :: String) -> (Int, List<Int>)!String do
  let input = Result.map_err(parse_json_value(body), fn _ -> "invalid_github_repository_request" end)?
  let (installation, repositories) = case input do
    JsonObject([("installation_id", JsonString(id)), ("repo_ids", JsonArray(ids))]) -> (id, ids)
    JsonObject([("repo_ids", JsonArray(ids)), ("installation_id", JsonString(id))]) -> (id, ids)
    _ -> return Err("invalid_github_repository_request")
  end
  if List.length(repositories) > 1000 do
    return Err("invalid_github_repository_request")
  end
  let installation_id = github_id(installation)?
  let ids = for item in repositories do
    case item do
      JsonString(id) -> github_id(id)?
      _ -> return Err("invalid_github_repository_request")
    end
  end
  Ok((installation_id, ids))
end

fn admitted(rows :: List<Map<String, String>>) -> String!String do
  case rows do
    [row] ->
      let receipt = Map.get(row, "receipt")
      if receipt == "" do Err("github_repository_access_denied") else Ok(receipt) end
    _ -> Err("github_repositories_unavailable")
  end
end

## Call inside the transaction with authenticated user, organization and project scope.
pub fn link_github_repositories_in(conn :: borrow PgConn,
  project_id :: Int,
  installation_id :: Int,
  repo_ids :: List<Int>,
  client_address :: String,
  user_agent :: String) -> List<Int>!String do
  let ids = "{" <> String.join(List.map(repo_ids, fn id -> "#{id}" end), ",") <> "}"
  let rows = Pg.query(conn,
    """
    SELECT coalesce(public.github_choose_repositories($1::bigint, $2::bigint, $3::bigint[],
      nullif($4, '')::inet, nullif($5, ''))::text, '') AS receipt
    """,
    ["#{project_id}", "#{installation_id}", ids, client_address, user_agent])?
  let receipt = Json.parse(admitted(rows)?)?
  let count = Json.array_length(receipt)?
  let linked = for index in 0..count do
    let row = Json.array_get(receipt, index)?
    let repo_id = Json.as_int(Json.object_get(row, "repo_id")?)?
    let audit = Json.object_get(row, "audit_id")?
    if !Json.is_null(audit) do
      let audit_id = Json.as_string(audit)?
      let default_ref = Json.as_string(Json.object_get(row, "default_ref")?)?
      let spec = json {
        queue: "github",
        worker: "repo.sync",
        request_key: "repo.connect:#{audit_id}",
        args: json {
          project_id: project_id,
          repository_id: repo_id,
          installation_id: installation_id,
          ref: default_ref
        }
      }
      let _ = Jobs.enqueue_in(conn, "bind-github", Json.encode(spec))?
      ()
    end
    repo_id
  end
  Ok(linked)
end

fn repository_request(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  token :: String,
  project_id :: String,
  changing :: Bool,
  ip_header :: String) -> String!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      if changing && !allow_session_mutation(session, origin, Request.header(request, "Origin"),
        Request.header(request, "Content-Type"), Request.header(request, "X-CSRF-Token")) do
        return Err("csrf_mismatch")
      end
      let project = visible_project_scope(conn, session, project_id)?
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", [project_id])?
      if changing do
        let (installation_id, repo_ids) = selection(Request.body(request))?
        let client = if ip_header == "" do "" else Option.unwrap_or(Request.header(request, ip_header), "") end
        let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
        let linked = link_github_repositories_in(conn, project.id, installation_id, repo_ids, client, agent)?
        let linked_repo_ids = List.map(linked, fn id -> "#{id}" end)
        return Ok(Json.encode(json { linked_repo_ids: linked_repo_ids }))
      end
      let installation = github_id(Option.unwrap_or(Request.query(request, "installation_id"), ""))?
      let rows = Pg.query(conn,
        "SELECT coalesce(public.github_repository_choices($1::bigint, $2::bigint)::text, '') AS receipt",
        [project_id, "#{installation}"])?
      admitted(rows)
    end)
end

fn failure(request :: Request, origin :: String, reason :: String) -> Response do
  let (status, code, message, fix) = case reason do
    "unauthenticated" ->
      (401, reason, "You are not signed in.", "Sign in and retry.")
    "csrf_mismatch" ->
      (403, reason, "The browser request could not be verified.", "Refresh and retry.")
    "project_not_found" ->
      (404, reason, "The project was not found.", "Open a project listed in your session.")
    "github_repository_access_denied" ->
      (403, reason, "You do not have access to these GitHub repositories.",
        "Ask a project owner or admin to connect the installation and verify repository access.")
    "invalid_github_repository_request" ->
      (400, reason, "The GitHub repository request is invalid.", "Send installation and repository IDs as decimal strings.")
    _ ->
      (503, "github_repositories_unavailable", "GitHub repository settings are temporarily unavailable.", "Try again.")
  end
  browser_error(request, origin, status, code, message, fix)
end

fn respond(request :: Request, pool :: PoolHandle, origin :: String, changing :: Bool, ip_header :: String) -> Response do
  if changing do
    case browser_post_rejection(request, origin) do
      Some(rejected) -> return rejected
      None -> ()
    end
  else
    let sent = Request.header(request, "Origin")
    if Option.is_some(sent) && !matches_app_origin(origin, sent) do
      return browser_error(request, origin, 403, "origin_mismatch",
        "This request did not come from the Bind web app.", "Send the request from the app origin.")
    end
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return failure(request, origin, "unauthenticated")
  end
  let project = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(project) == None do
    return failure(request, origin, "project_not_found")
  end
  case repository_request(request, pool, origin, token, project, changing, ip_header) do
    Ok(body) -> browser_response(request, origin, 200, body, %{"Content-Type" => "application/json"})
    Err(reason) -> failure(request, origin, reason)
  end
end

pub fn register_github_repository_routes(router :: Router, pool :: PoolHandle, origin :: String) -> Router do
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  let path = "/v1/projects/:project_id/github/repositories"
  router
    |> HTTP.on_get(path, fn(request :: Request) -> respond(request, pool, origin, false, ip_header) end)
    |> HTTP.on_post(path, fn(request :: Request) -> respond(request, pool, origin, true, ip_header) end)
end
