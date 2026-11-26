from GithubProvider import (
  GithubOAuth,
  VerifiedGithubIdentity,
  authorization_url,
  fetch_github_identity
)
from OauthForm import decode_query, encode_component, local_return_path
from Session import allow_browser_mutation

# Resolve the verified identity with GithubIdentity.resolve_github_user and
# issue or rotate the session in one transaction. Return the cookie after commit.
pub type IssueGithubSession = Fun(VerifiedGithubIdentity, Option<String>) -> Result<String, String>

# The caller obtains the client IP from trusted ingress and charges the
# confirmation attempt independently of the session transaction.
pub type AllowGithubConfirmation = Fun(Request) -> Result<Bool, String>

fn cookie_prefix() -> String do
  "__Host-bind_github_oauth="
end

fn valid_credential(value :: String) -> Bool do
  Regex.is_match(~r/^[a-f0-9]{64}$/, value)
end

fn valid_code(value :: String) -> Bool do
  Regex.is_match(~r/^[!-~]{1,1024}$/, value)
end

fn token_hash(token :: String) -> String!String do
  if !valid_credential(token) do
    return Err("invalid OAuth credential")
  end
  Ok(Crypto.sha256_hex(Bytes.from_hex(token)?))
end

fn browser_credential(header :: Option<String>) -> String!String do
  case header do
    None -> Err("no OAuth browser credential")
    Some(value) ->
      let cookies = List.map(String.split(value, ";"), String.trim)
      case List.filter(cookies, fn(cookie) -> String.starts_with(cookie, cookie_prefix()) end) do
        [pair] -> Ok(String.slice(pair, String.length(cookie_prefix()), String.length(pair)))
        _ -> Err("invalid OAuth browser credential")
      end
  end
end

fn query_field(request :: Request, key :: String) -> String!String do
  case Request.query(request, key) do
    Some(value) -> decode_query(value)
    None -> Err("missing OAuth query parameter")
  end
end

fn json_string(body :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(body, key)?)
end

fn start_return_path(request :: Request) -> String!String do
  let body = Json.parse(Request.body(request))?
  Ok(local_return_path(json_string(body, "return_to")?))
end

fn allowed_post(request :: Request, app_origin :: String) -> Bool do
  allow_browser_mutation(app_origin,
    Request.header(request, "Origin"),
    Request.header(request, "Content-Type"))
end

fn random_credential() -> Bytes!String do
  case Crypto.random_bytes(32) do
    Ok(bytes)
    Err(_) -> Err("could not generate OAuth credential")
  end
end

fn create_state(pool :: PoolHandle, path :: String) -> (String, String)!String do
  let state = random_credential()?
  let browser = random_credential()?
  let _ = Pool.execute(pool,
    """
    INSERT INTO public.github_oauth_states (state_hash, browser_hash, return_to, expires_at)
    VALUES (decode($1, 'hex'), decode($2, 'hex'), $3, statement_timestamp() + interval '10 minutes')
    """,
    [Crypto.sha256_hex(state), Crypto.sha256_hex(browser), path])?
  Ok((Bytes.to_hex(state), Bytes.to_hex(browser)))
end

fn consume_state(pool :: PoolHandle, state :: String, browser :: String) -> Option<String>!String do
  let rows = Pool.query(pool,
    """
    DELETE FROM public.github_oauth_states
    WHERE state_hash = decode($1, 'hex') AND browser_hash = decode($2, 'hex')
      AND expires_at > clock_timestamp()
    RETURNING return_to, (expires_at > clock_timestamp())::text AS valid
    """,
    [state, browser])?
  case rows do
    [row] when Map.get(row, "valid") == "true" -> Ok(Some(Map.get(row, "return_to")))
    _ -> Ok(None)
  end
end

pub fn prune_github_oauth_states(pool :: PoolHandle) -> Int!String do
  Pool.execute(pool,
    "DELETE FROM public.github_oauth_states WHERE expires_at <= statement_timestamp()",
    [])
end

fn headers() -> Map<String, String> do
  %{"Cache-Control" => "no-store", "Referrer-Policy" => "no-referrer"}
end

fn redirect(location :: String) -> Response do
  let response_headers = Map.put(headers(), "Location", location)
  HTTP.response_with_headers(303, "", response_headers)
end

fn success(body :: String, cookie :: String) -> Response do
  HTTP.response_with_headers(200, body, Map.put(headers(), "Set-Cookie", cookie))
end

fn error_response(status :: Int, code :: String, message :: String, fix :: String) -> Response do
  HTTP.response_with_headers(status,
    json { error: json { code: code, message: message, fix: fix } },
    headers())
end

fn unavailable() -> Response do
  error_response(503,
    "sign_in_unavailable",
    "GitHub sign-in is unavailable.",
    "Try again in a moment.")
end

fn invalid_sign_in() -> Response do
  error_response(400,
    "github_oauth_invalid",
    "This GitHub sign-in request is invalid or expired.",
    "Start again in the same browser.")
end

fn rejected_request() -> Response do
  error_response(403,
    "request_rejected",
    "This GitHub sign-in request was rejected.",
    "Start again from the Bind app.")
end

fn start(pool :: PoolHandle, config :: GithubOAuth, request :: Request) -> Response do
  if !allowed_post(request, config.app_origin) do
    return rejected_request()
  end
  let path = case start_return_path(request) do
    Ok(path) -> path
    Err(_) -> return error_response(400,
      "invalid_request",
      "A return path is required.",
      "Send return_to as a JSON string.")
  end
  case create_state(pool, path) do
    Ok((state, browser)) ->
      let cookie = "#{cookie_prefix()}#{browser}; Max-Age=600; Path=/; Secure; HttpOnly; SameSite=Lax"
      success(json { authorization_url: authorization_url(config, state, browser) }, cookie)
    Err(_) -> unavailable()
  end
end

fn complete_sign_in(config :: GithubOAuth,
  issue_session :: IssueGithubSession,
  cookie :: Option<String>,
  path :: String,
  code :: String,
  verifier :: String) -> Response do
  case fetch_github_identity(config, code, verifier) do
    Err(_) -> unavailable()
    Ok(None) ->
      error_response(403,
        "github_verified_primary_email_required",
        "GitHub did not provide a verified primary email.",
        "Verify your primary email in GitHub and try again.")
    Ok(Some(identity)) ->
      case issue_session(identity, cookie) do
        Ok(session_cookie) -> success(json { return_to: local_return_path(path) }, session_cookie)
        Err(_) -> unavailable()
      end
  end
end

fn callback(app_origin :: String, request :: Request) -> Response do
  case (Request.query(request, "error"),
    query_field(request, "code"),
    query_field(request, "state")) do
    (None, Ok(code), Ok(state)) when valid_code(code) && valid_credential(state) ->
      redirect(app_origin <> "/login/github/confirm#code=#{encode_component(code)}&state=#{state}")
    _ -> invalid_sign_in()
  end
end

fn confirmation_credentials(request :: Request,
  cookie :: Option<String>) -> (String, String, String, String)!String do
  let body = Json.parse(Request.body(request))?
  let code = json_string(body, "code")?
  if !valid_code(code) do
    return Err("invalid OAuth code")
  end
  let state_hash = token_hash(json_string(body, "state")?)?
  let verifier = browser_credential(cookie)?
  Ok((state_hash, token_hash(verifier)?, code, verifier))
end

fn confirm(pool :: PoolHandle,
  config :: GithubOAuth,
  issue_session :: IssueGithubSession,
  request :: Request) -> Response do
  let cookie = Request.header(request, "Cookie")
  case confirmation_credentials(request, cookie) do
    Err(_) -> invalid_sign_in()
    Ok((state_hash, browser_hash, code, verifier)) ->
      case consume_state(pool, state_hash, browser_hash) do
        Err(_) -> unavailable()
        Ok(None) -> invalid_sign_in()
        Ok(Some(path)) -> complete_sign_in(config, issue_session, cookie, path, code, verifier)
      end
  end
end

pub fn register_github_oauth_routes(router :: Router,
  pool :: PoolHandle,
  config :: GithubOAuth,
  allow_confirmation :: AllowGithubConfirmation,
  issue_session :: IssueGithubSession) -> Router do
  let start_handler = fn(request :: Request) -> start(pool, config, request) end
  let app_origin = config.app_origin
  let callback_handler = fn(request :: Request) -> callback(app_origin, request) end
  let confirm_handler = fn(request :: Request) do
    if !allowed_post(request, app_origin) do
      return rejected_request()
    end
    case allow_confirmation(request) do
      Ok(true) -> confirm(pool, config, issue_session, request)
      Ok(false) -> error_response(429,
        "sign_in_rate_limited",
        "Too many sign-in attempts.",
        "Try again later.")
      Err(_) -> unavailable()
    end
  end
  router
    |> HTTP.on_post("/v1/auth/github/start", start_handler)
    |> HTTP.on_get("/v1/auth/github/callback", callback_handler)
    |> HTTP.on_post("/v1/auth/github/confirm", confirm_handler)
end
