from AuthGithub import ClientAddress
from MagicLink import MagicLinkConfig, ConsumedLink, normalize_mailbox, random_credential, credential_hash, admit_magic_request, send_magic_link, consume_magic_link
from MagicLinkPolicy import link_lifetime_minutes
from OauthForm import local_return_path
from OauthPolicy import identity_consistent, single_identity_write
from Session import allow_browser_mutation, matches_app_origin, allow_sign_in_attempt, issue_session, read_session_cookie

type EmailConfirmation do
  SignedIn(String, String)
  NeedOriginalBrowser
  LinkExpired
end

# All verified address writers take the same address lock as GithubIdentity.
fn resolve_email_user(conn :: borrow PgConn, email :: String) -> (String, Bool)!String do
  let _ = Pg.query(conn,
    """SELECT pg_advisory_xact_lock(1112491080, hashtext(lower($1 COLLATE "C")))::text""",
    [email])?
  let subjects = Pg.query(conn, """
    SELECT user_id::text AS user_id FROM public.identities
    WHERE provider = 'email' AND subject = $1
    AND email_verified AND lower(email COLLATE "C") = $1
    """, [email])?
  let addresses = Pg.query(conn, """
    SELECT DISTINCT user_id::text AS user_id FROM public.identities
    WHERE email_verified AND lower(email COLLATE "C") = $1
    """, [email])?
  case (subjects, addresses) do
    ([subject], [address]) ->
      let user_id = Map.get(subject, "user_id")
      if !identity_consistent(user_id == Map.get(address, "user_id")) do
        return Err("verified email belongs to a different user")
      end
      return Ok((user_id, false))
    _ -> ()
  end
  let user_id = case (subjects, addresses) do
    ([], [address]) -> Map.get(address, "user_id")
    ([], []) ->
      let rows = Pg.query(conn,
        "INSERT INTO public.users (display_name) VALUES (NULL) RETURNING id::text AS user_id", [])?
      Map.get(List.head(rows), "user_id")
    _ -> return Err("ambiguous verified identity")
  end
  let affected = Pg.execute(conn, """
    INSERT INTO public.identities (provider, subject, user_id, email, email_verified)
    VALUES ('email', $1, $2::uuid, $1, true)
    ON CONFLICT (provider, subject) DO NOTHING
    """, [email, user_id])?
  if !single_identity_write(affected) do
    return Err("email subject belongs to an existing identity")
  end
  Ok((user_id, true))
end

fn audit_scope(conn :: borrow PgConn) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.org_id', '00000000-0000-0000-0000-000000000000', true)", [])?
  Ok(())
end

fn append_audit(conn :: borrow PgConn, actor_type :: String, actor_id :: String,
  action :: String, target_id :: String, address :: String, agent :: String) -> Unit!String do
  let _ = Pg.execute(conn, """
    INSERT INTO public.audit_log (actor_type, actor_id, action, target_type, target_id, client_address, user_agent, metadata)
    VALUES ($1, nullif($2, ''), $3, 'identity', nullif($4, ''), $5::inet, nullif($6, ''), '{"provider":"email"}')
    """, [actor_type, actor_id, action, target_id, address, agent])?
  Ok(())
end

fn confirm_session(pool :: PoolHandle, token :: String, nonce :: Option<String>,
  address :: String, request :: Request) -> EmailConfirmation!String do
  let previous = read_session_cookie(Request.header(request, "Cookie"))
  let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let consumed = consume_magic_link(conn, token, nonce)?
    audit_scope(conn)?
    case consumed do
      Consumed(email, path) ->
        let (user_id, linked) = resolve_email_user(conn, email)?
        let session = issue_session(conn, user_id, previous)?
        if linked do
          append_audit(conn, "user", user_id, "identity_link", user_id, address, agent)?
        end
        append_audit(conn, "user", user_id, "sign_in", user_id, address, agent)?
        Ok(SignedIn(session.set_cookie, local_return_path(path)))
      OtherBrowser ->
        append_audit(conn, "system", "", "failed_sign_in", "", address, agent)?
        Ok(NeedOriginalBrowser)
      Expired ->
        append_audit(conn, "system", "", "failed_sign_in", "", address, agent)?
        Ok(LinkExpired)
    end
  end)
end

fn record_failure(pool :: PoolHandle, address :: String, request :: Request) -> Unit!String do
  let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    audit_scope(conn)?
    append_audit(conn, "system", "", "failed_sign_in", "", address, agent)
  end)
end

fn cookie_prefix() -> String do
  "__Host-bind_magic_nonce="
end

fn browser_nonce(request :: Request) -> Option<String> do
  case Request.header(request, "Cookie") do
    Some(value) ->
      let cookies = List.map(String.split(value, ";"), String.trim)
      case List.filter(cookies, fn(cookie) do String.starts_with(cookie, cookie_prefix()) end) do
        [pair] ->
          let nonce = String.slice(pair, String.length(cookie_prefix()), String.length(pair))
          case credential_hash(nonce) do
            Some(_) -> Some(nonce)
            None -> None
          end
        _ -> None
      end
    _ -> None
  end
end

fn browser_headers(request :: Request, origin :: String) -> Map<String, String> do
  let base = %{"Cache-Control" => "no-store", "Referrer-Policy" => "no-referrer", "Vary" => "Origin"}
  if matches_app_origin(origin, Request.header(request, "Origin")) do
    base |> Map.put("Access-Control-Allow-Origin", origin)
      |> Map.put("Access-Control-Allow-Credentials", "true")
  else
    base
  end
end

fn preflight(request :: Request, origin :: String) -> Response do
  if Request.method(request) != "OPTIONS" do
    return HTTP.response(404, "")
  end
  if !matches_app_origin(origin, Request.header(request, "Origin")) do
    return HTTP.response(403, "")
  end
  let headers = browser_headers(request, origin)
    |> Map.put("Access-Control-Allow-Methods", "POST")
    |> Map.put("Access-Control-Allow-Headers", "Content-Type")
  HTTP.response_with_headers(204, "", headers)
end

fn success(request :: Request, origin :: String, status :: Int, body :: String, cookie :: String) -> Response do
  HTTP.response_with_headers(status, body, Map.put(browser_headers(request, origin), "Set-Cookie", cookie))
end

fn error_response(request :: Request, origin :: String, status :: Int, code :: String, message :: String, fix :: String) -> Response do
  HTTP.response_with_headers(status, json { error: json { code: code, message: message, fix: fix } }, browser_headers(request, origin))
end

fn unavailable(request :: Request, origin :: String) -> Response do
  error_response(request, origin, 503, "sign_in_unavailable", "Email sign-in is unavailable.", "Try again in a moment.")
end

fn rejected(request :: Request, origin :: String) -> Response do
  error_response(request, origin, 403, "request_rejected", "This sign-in request was rejected.", "Start again from the Bind app.")
end

fn limited(request :: Request, origin :: String) -> Response do
  error_response(request, origin, 429, "sign_in_rate_limited", "Too many sign-in attempts.", "Try again later.")
end

fn expired(request :: Request, origin :: String) -> Response do
  error_response(request, origin, 400, "login_link_expired", "This sign-in link is no longer valid.", "Request a new link.")
end

fn allowed_post(request :: Request, origin :: String) -> Bool do
  allow_browser_mutation(origin, Request.header(request, "Origin"), Request.header(request, "Content-Type"))
end

fn json_string(body :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(body, key)?)
end

fn request_fields(request :: Request) -> (String, String)!String do
  let body = Json.parse(Request.body(request))?
  let email = json_string(body, "email")?
  Ok((email, local_return_path(json_string(body, "return_to")?)))
end

fn request_nonce(request :: Request) -> String!String do
  case browser_nonce(request) do
    Some(nonce) -> Ok(nonce)
    None -> Ok(Bytes.to_hex(random_credential()?))
  end
end

fn start(pool :: PoolHandle, config :: MagicLinkConfig, address :: String, request :: Request) -> Response do
  let origin = config.app_origin
  let (input, path) = case request_fields(request) do
    Ok(value) -> value
    Err(_) -> return error_response(request, origin, 400, "invalid_request", "An email address and return path are required.", "Start again from the Bind app.")
  end
  let email = case normalize_mailbox(input) do
    Ok(value) -> Some(value)
    Err(_) -> None
  end
  case admit_magic_request(pool, address, email) do
    Err(_) -> return unavailable(request, origin)
    Ok((false, _)) -> return limited(request, origin)
    Ok((true, should_send)) ->
      let nonce = case request_nonce(request) do
        Ok(value) -> value
        Err(_) -> return unavailable(request, origin)
      end
      case (should_send, email) do
        (true, Some(recipient)) ->
          case send_magic_link(pool, config, recipient, nonce, path) do
            Err(_) -> return unavailable(request, origin)
            Ok(_) -> ()
          end
        _ -> ()
      end
      let cookie = "#{cookie_prefix()}#{nonce}; Max-Age=#{link_lifetime_minutes() * 60}; Path=/; Secure; HttpOnly; SameSite=Lax"
      success(request, origin, 202, json { status: "check_your_inbox" }, cookie)
  end
end

fn confirm_token(request :: Request) -> String!String do
  json_string(Json.parse(Request.body(request))?, "token")
end

fn confirm(pool :: PoolHandle, origin :: String, address :: String, request :: Request) -> Response do
  case Repo.transaction(pool, fn(conn :: borrow PgConn) do allow_sign_in_attempt(conn, address) end) do
    Err(_) -> return unavailable(request, origin)
    Ok(false) ->
      case record_failure(pool, address, request) do
        Err(_) -> return unavailable(request, origin)
        Ok(_) -> return limited(request, origin)
      end
    Ok(true) -> ()
  end
  let token = case confirm_token(request) do
    Ok(value) -> value
    Err(_) -> ""
  end
  case confirm_session(pool, token, browser_nonce(request), address, request) do
    Ok(SignedIn(cookie, path)) -> success(request, origin, 200, json { return_to: path }, cookie)
    Ok(NeedOriginalBrowser) -> error_response(request, origin, 400, "login_link_other_browser",
      "Open the link in the browser that requested it.", "Request a new link here if needed.")
    Ok(LinkExpired) -> expired(request, origin)
    Err(_) ->
      let _ = record_failure(pool, address, request)
      unavailable(request, origin)
  end
end

pub fn register_email_auth(router :: Router, pool :: PoolHandle, config :: MagicLinkConfig,
  client_address :: ClientAddress) -> Router do
  let origin = config.app_origin
  let start_handler = fn(request :: Request) do
    if !allowed_post(request, origin) do
      return rejected(request, origin)
    end
    case client_address(request) do
      Ok(address) -> start(pool, config, address, request)
      Err(_) -> unavailable(request, origin)
    end
  end
  let confirm_handler = fn(request :: Request) do
    if !allowed_post(request, origin) do
      return rejected(request, origin)
    end
    case client_address(request) do
      Ok(address) -> confirm(pool, origin, address, request)
      Err(_) -> unavailable(request, origin)
    end
  end
  router
    |> HTTP.on_post("/v1/auth/email", start_handler)
    |> HTTP.on_post("/v1/auth/email/confirm", confirm_handler)
    |> HTTP.route("/v1/auth/email", fn(request :: Request) -> preflight(request, origin) end)
    |> HTTP.route("/v1/auth/email/confirm", fn(request :: Request) -> preflight(request, origin) end)
end
