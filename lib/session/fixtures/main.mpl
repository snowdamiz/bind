# Integration fixture only. The driver supplies a disposable local database
# port; no caller-supplied DSN, account, token, or client address is accepted.
# HTTP.serve at the target Mesh revision requires an isolated test runner.
from Session import (
  allow_browser_mutation,
  allow_session_mutation,
  allow_sign_in_attempt,
  authenticate_session,
  invalidate_session,
  invalidate_user_sessions,
  issue_session,
  prune_sign_in_attempts,
  read_session_cookie,
  rotate_session
)

fn app_origin() -> String do
  "https://app.bind.test"
end

fn database_url() -> String do
  let port = Env.get_int("BIND_SESSION_TEST_DB_PORT", 0)
  "postgresql://bind_session_test@127.0.0.1:#{port}/postgres?sslmode=disable"
end

fn check(condition :: Bool, message :: String) -> Unit!String do
  if condition do
    Ok(())
  else
    Err(message)
  end
end

fn required<T>(value :: Option<T>, message :: String) -> T!String do
  case value do
    Some(found) -> Ok(found)
    None -> Err(message)
  end
end

fn extract_token(set_cookie :: String) -> String!String do
  required(read_session_cookie(Some(set_cookie)), "issued cookie is malformed")
end

# Bracket the rotation with PostgreSQL clock readings so the check is not
# dependent on a ten-second wall-clock tolerance or an arbitrary sleep.
fn remaining_lifetime(conn :: borrow PgConn, user_id :: String) -> Int!String do
  let rows = Pg.query(conn,
    "SELECT floor(extract(epoch FROM (created_at - statement_timestamp())) + 5184000)::bigint AS remaining "
      <> "FROM public.sessions WHERE user_id = $1::uuid",
    [user_id])?
  case rows do
    [row] -> required(String.to_int(Map.get(row, "remaining")), "invalid remaining lifetime")
    _ -> Err("expected one synthetic session")
  end
end

fn check_lifecycle(conn :: borrow PgConn) -> Unit!String do
  let rows = Pg.query(conn, "INSERT INTO public.users DEFAULT VALUES RETURNING id", [])?
  let user_id = Map.get(List.head(rows), "id")
  let initial = issue_session(conn, user_id, None)?
  let old_token = extract_token(initial.set_cookie)?
  check(String.ends_with(initial.set_cookie,
      "; Max-Age=5184000; Path=/; Secure; HttpOnly; SameSite=Lax"),
    "initial cookie attributes")?
  let bytes = Bytes.from_hex(old_token)?
  let hash = Crypto.sha256_hex(bytes)
  let stored = Pg.query(conn,
    "SELECT encode(token_hash, 'hex') AS hash FROM public.sessions WHERE user_id = $1::uuid",
    [user_id])?
  check(List.length(stored) == 1 && Map.get(List.head(stored), "hash") == hash,
    "only the hash should be stored")?
  let _ = Pg.execute(conn,
    "UPDATE public.sessions SET authenticated_at = statement_timestamp() - interval '1416 hours', "
      <> "created_at = statement_timestamp() - interval '1416 hours', "
      <> "last_seen_at = statement_timestamp() - interval '312 hours' WHERE user_id = $1::uuid",
    [user_id])?
  let live = authenticate_session(conn, old_token)?
  let session = required(live, "last activity 13 days ago should still be active")?
  check(session.user_id == user_id && session.csrf_token == initial.csrf_token,
    "session identity and CSRF round trip")?
  let recent = Pg.query(conn,
    "SELECT 1 FROM public.sessions WHERE user_id = $1::uuid AND last_seen_at > statement_timestamp() - interval '1 minute'",
    [user_id])?
  check(List.length(recent) == 1, "authentication should advance idle expiry")?
  let origin = Some(app_origin())
  let json_type = Some("application/json")
  check(allow_session_mutation(session, app_origin(), origin, json_type, Some(initial.csrf_token)),
    "same-origin JSON with the session CSRF token should pass")?
  check(!allow_session_mutation(session, app_origin(), origin, json_type, None),
    "an omitted CSRF tag must fail")?
  let before_rotation = remaining_lifetime(conn, user_id)?
  let replacement = rotate_session(conn, old_token)?
  let rotated = required(replacement, "role-change rotation should succeed")?
  let token = extract_token(rotated.set_cookie)?
  let after_rotation = remaining_lifetime(conn, user_id)?
  let revoked = authenticate_session(conn, old_token)?
  check(revoked == None, "rotation must revoke the old token")?
  let rotated_live = authenticate_session(conn, token)?
  let rotated_session = required(rotated_live, "rotated token should be active")?
  check(rotated_session.authenticated_at == session.authenticated_at,
    "rotation must preserve the sign-in time")?
  check(rotated.csrf_token == rotated_session.csrf_token
      && rotated.csrf_token != initial.csrf_token,
    "rotation must also replace the CSRF token")?
  check(allow_session_mutation(rotated_session, app_origin(), origin, json_type, Some(rotated.csrf_token)),
    "the rotated session accepts its newly issued tag")?
  let max_age = List.get(String.split(rotated.set_cookie, "; "), 1)
  let seconds = String.to_int(List.get(String.split(max_age, "="), 1))
  let remaining = required(seconds, "rotated cookie max age is malformed")?
  check(remaining > 0 && remaining <= 86_400
      && remaining <= before_rotation && remaining >= after_rotation,
    "rotation must preserve the absolute cookie deadline")?
  let _ = Pg.execute(conn,
    "UPDATE public.sessions SET authenticated_at = statement_timestamp() - interval '1440 hours', "
      <> "created_at = statement_timestamp() - interval '1440 hours' WHERE user_id = $1::uuid",
    [user_id])?
  let expired = authenticate_session(conn, token)?
  let expired_rotation = rotate_session(conn, token)?
  check(expired == None && expired_rotation == None,
    "absolute expiry at 60 days should override recent activity")?
  let signed_in = issue_session(conn, user_id, Some(token))?
  let fresh_token = extract_token(signed_in.set_cookie)?
  let _ = Pg.execute(conn,
    "UPDATE public.sessions SET authenticated_at = statement_timestamp() - interval '337 hours', "
      <> "created_at = statement_timestamp() - interval '337 hours', "
      <> "last_seen_at = statement_timestamp() - interval '336 hours' WHERE user_id = $1::uuid",
    [user_id])?
  let idle_expired = authenticate_session(conn, fresh_token)?
  check(idle_expired == None, "idle expiry should reject the old session at 14 days")?
  let existing = issue_session(conn, user_id, Some(fresh_token))?
  let existing_token = extract_token(existing.set_cookie)?
  let failed_replacement = issue_session(conn,
    "00000000-0000-0000-0000-000000000000",
    Some(existing_token))
  case failed_replacement do
    Ok(_) -> return Err("replacing a session for a missing user should fail")
    Err(_) -> ()
  end
  let still_active = authenticate_session(conn, existing_token)?
  let _ = required(still_active, "a failed replacement should keep the old cookie active")?
  let signed_in_again = issue_session(conn, user_id, Some(existing_token))?
  let current_token = extract_token(signed_in_again.set_cookie)?
  let old_sign_in = authenticate_session(conn, existing_token)?
  check(old_sign_in == None, "sign-in must invalidate the previously active cookie")?
  invalidate_session(conn, current_token)?
  invalidate_session(conn, current_token)?
  let signed_out = authenticate_session(conn, current_token)?
  check(signed_out == None, "sign-out must revoke the cookie and support retries")?
  let _ = issue_session(conn, user_id, None)?
  let _ = issue_session(conn, user_id, None)?
  let remaining_sessions = invalidate_user_sessions(conn, user_id)?
  check(remaining_sessions == 2, "user-wide invalidation must revoke all of the user's sessions")
end

fn check_window(conn :: borrow PgConn) -> Unit!String do
  let ip = "198.51.100.1"
  let _ = Pg.execute(conn,
    "INSERT INTO public.sign_in_attempts VALUES ($1::inet, ARRAY[statement_timestamp() - interval '10 minutes'] "
      <> "|| array_fill(statement_timestamp() - interval '2 minutes', ARRAY[9]))",
    [ip])?
  let allowed = allow_sign_in_attempt(conn, ip)?
  let blocked = allow_sign_in_attempt(conn, ip)?
  check(allowed && !blocked, "rolling window should free exactly one slot")?
  let mapped = allow_sign_in_attempt(conn, "::ffff:198.51.100.4")?
  let canonical = Pg.query(conn,
    "SELECT 1 FROM public.sign_in_attempts WHERE client_ip = $1::inet",
    ["198.51.100.4"])?
  check(mapped && List.length(canonical) == 1, "mapped IPv4 should be stored canonically")?
  let _ = Pg.execute(conn,
    "UPDATE public.sign_in_attempts SET attempts = ARRAY[statement_timestamp() - interval '11 minutes'] WHERE client_ip = $1::inet",
    [ip])?
  let pruned = prune_sign_in_attempts(conn)?
  check(pruned == 1, "pruning should remove inactive rate-limit entries")
end

fn confirm(request :: Request, address :: String) -> Response do
  if !allow_browser_mutation(app_origin(),
    Request.header(request, "Origin"),
    Request.header(request, "Content-Type")) do
    return HTTP.response(403, "{}")
  end
  case Pg.connect(database_url()) do
    Ok(conn) ->
      let result = allow_sign_in_attempt(conn, address)
      Pg.close(conn)
      case result do
        Ok(true) -> HTTP.response(200, "{}")
        Ok(false) -> HTTP.response(429, "{}")
        Err(_) -> HTTP.response(500, "{}")
      end
    Err(_) -> HTTP.response(500, "{}")
  end
end

# Fixed documentation-only client addresses for the two scenarios. These
# handlers perform no real account action, and aren't application routes.
fn confirm_serial(request :: Request) -> Response do
  confirm(request, "198.51.100.2")
end

fn confirm_concurrent(request :: Request) -> Response do
  confirm(request, "198.51.100.3")
end

fn ready(_request :: Request) -> Response do
  HTTP.response(200, "bind-session-fixture")
end

fn check_database(conn :: borrow PgConn) -> Unit!String do
  check_lifecycle(conn)?
  println("PASS: hashed session, rolling and absolute expiry, rotation, CSRF, and invalidation")
  check_window(conn)?
  println("PASS: rolling sign-in window, mapped IPv4, and pruning")
  Ok(())
end

fn run() -> Unit!String do
  let db_port = Env.get_int("BIND_SESSION_TEST_DB_PORT", 0)
  let port = Env.get_int("BIND_SESSION_TEST_HTTP_PORT", 0)
  if db_port <= 0 || db_port > 65535 || port < 0 || port > 65535 do
    return Err("fixture requires a disposable localhost database port")
  end
  if port > 0 do
    Process.install_shutdown_signals()
    HTTP.router()
      |> HTTP.on_get("/session-fixture/ready", ready)
      |> HTTP.on_post("/session-fixture/confirm/serial", confirm_serial)
      |> HTTP.on_post("/session-fixture/confirm/concurrent", confirm_concurrent)
      |> HTTP.serve_on("127.0.0.1", port)
    if !Process.shutdown_requested() do
      return Err("session fixture listener stopped unexpectedly")
    end
    Ok(())
  else
    let conn = Pg.connect(database_url())?
    let tested = check_database(conn)
    Pg.close(conn)
    tested
  end
end

fn main() do
  case run() do
    Ok(()) -> ()
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
