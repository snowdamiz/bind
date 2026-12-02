from SessionPolicy import (
  absolute_seconds,
  idle_seconds,
  sign_in_window_seconds,
  sign_in_limit,
  credential_hex_length,
  origin_allowed,
  browser_mutation_allowed,
  csrf_candidate_allowed,
  cookie_max_age,
  attempt_admitted
)

pub struct IssuedSession do
  set_cookie :: String
  csrf_token :: String
end

pub struct AuthenticatedSession do
  user_id :: String
  authenticated_at :: Int
  csrf_token :: String
end

fn cookie_prefix() -> String do
  "__Host-bind_session="
end

fn session_cookie(token :: String, max_age :: Int) -> String do
  "#{cookie_prefix()}#{token}; Max-Age=#{cookie_max_age(max_age)}; Path=/; Secure; HttpOnly; SameSite=Lax"
end

pub fn clear_session_cookie() -> String do
  session_cookie("", 0)
end

fn token_bytes(token :: String) -> Option<Bytes> do
  if !credential_hex_length(String.length(token)) do
    return None
  end
  case Bytes.from_hex(token) do
    Ok(bytes) when Bytes.to_hex(bytes) == token -> Some(bytes)
    _ -> None
  end
end

pub fn read_session_cookie(header :: Option<String>) -> Option<String> do
  case header do
    Some(value) ->
      let cookies = List.map(String.split(value, ";"), String.trim)
      let matches = List.filter(cookies, fn(pair) do String.starts_with(pair, cookie_prefix()) end)
      case matches do
        [pair] ->
          let token = String.slice(pair, String.length(cookie_prefix()), String.length(pair))
          case token_bytes(token) do
            Some(_) -> Some(token)
            _ -> None
          end
        _ -> None
      end
    _ -> None
  end
end

fn csrf_for(bytes :: Bytes) -> String!String do
  case Secret.from_bytes(bytes) do
    Ok(secret) ->
      let result = Crypto.hmac_sha256_tag(secret, Bytes.from_utf8("bind:session:csrf:v1"))
      Secret.destroy(secret)
      case result do
        Ok(tag) -> Ok(Bytes.to_hex(tag))
        Err(_) -> Err("could not derive CSRF token")
      end
    Err(_) -> Err("could not initialize CSRF key")
  end
end

fn mint_credentials() -> (Bytes, String)!String do
  case Crypto.random_bytes(32) do
    Ok(bytes) ->
      let csrf = csrf_for(bytes)?
      Ok((bytes, csrf))
    Err(_) -> Err("could not generate session token")
  end
end

# Only these predicates are for browser credentials. Bearer and webhook routes
# may bypass them after authenticating with their respective credentials.
pub fn matches_app_origin(app_origin :: String, origin :: Option<String>) -> Bool do
  origin_allowed(app_origin != "" && app_origin != "null", origin == Some(app_origin))
end

pub fn allow_browser_mutation(app_origin :: String,
  origin :: Option<String>,
  content_type :: Option<String>) -> Bool do
  case content_type do
    Some(value) ->
      case String.split(value, ";") do
        media_type :: _ ->
          browser_mutation_allowed(matches_app_origin(app_origin, origin),
            String.to_lower(String.trim(media_type)) == "application/json",
            !String.contains(value, ","))
        [] -> false
      end
    None -> false
  end
end

pub fn allow_session_mutation(session :: AuthenticatedSession,
  app_origin :: String,
  origin :: Option<String>,
  content_type :: Option<String>,
  csrf_token :: Option<String>) -> Bool do
  case csrf_token do
    Some(token) ->
      csrf_candidate_allowed(allow_browser_mutation(app_origin, origin, content_type),
        String.length(token))
        && Bytes.secure_equals(Bytes.from_utf8(token), Bytes.from_utf8(session.csrf_token))
    None -> false
  end
end

# Call only after verifying sign-in. If the browser presented a session,
# replacing it and inserting the new one are atomic on the caller's connection.
# Return the cookie to the issuing browser only after commit.
pub fn issue_session(conn :: borrow PgConn,
  user_id :: String,
  previous_token :: Option<String>) -> IssuedSession!String do
  let previous_hash = case previous_token do
    Some(token) ->
      case token_bytes(token) do
        Some(bytes) -> Crypto.sha256_hex(bytes)
        None -> ""
      end
    None -> ""
  end
  let (bytes, csrf) = mint_credentials()?
  let sql = "WITH revoked AS (DELETE FROM public.sessions WHERE token_hash = decode($3, 'hex')) "
    <> "INSERT INTO public.sessions (token_hash, user_id, authenticated_at, created_at, last_seen_at) "
    <> "VALUES (decode($1, 'hex'), $2::uuid, statement_timestamp(), statement_timestamp(), statement_timestamp())"
  let _ = Pg.execute(conn, sql, [Crypto.sha256_hex(bytes), user_id, previous_hash])?
  Ok(IssuedSession {
    set_cookie: session_cookie(Bytes.to_hex(bytes), absolute_seconds()),
    csrf_token: csrf
  })
end

# PostgreSQL time is authoritative. All comparisons and the touch use one
# statement timestamp, elapsed seconds (not local calendar days), and strict
# cutoffs: exactly 14 idle days or 60 days of age is expired.
fn active_session() -> String do
  " WHERE token_hash = decode($1, 'hex') "
    <> "AND last_seen_at > statement_timestamp() - make_interval(secs => #{idle_seconds()}) "
    <> "AND created_at > statement_timestamp() - make_interval(secs => #{absolute_seconds()})"
end

# authenticated_at is Unix seconds. This lookup advances idle expiry.
pub fn authenticate_session(conn :: borrow PgConn,
  token :: String) -> Option<AuthenticatedSession>!String do
  case token_bytes(token) do
    None -> Ok(None)
    Some(bytes) ->
      let sql = "UPDATE public.sessions SET last_seen_at = greatest(last_seen_at, statement_timestamp())"
        <> active_session()
        <> " RETURNING user_id, floor(extract(epoch FROM authenticated_at))::bigint AS authenticated_at"
      let rows = Pg.query(conn, sql, [Crypto.sha256_hex(bytes)])?
      case rows do
        [] -> Ok(None)
        row :: _ ->
          case String.to_int(Map.get(row, "authenticated_at")) do
            Some(authenticated_at) ->
              let csrf = csrf_for(bytes)?
              Ok(Some(AuthenticatedSession {
                user_id: Map.get(row, "user_id"),
                authenticated_at: authenticated_at,
                csrf_token: csrf
              }))
            None -> Err("invalid session authentication time")
          end
      end
  end
end

# Rotate the presented session on a role change. Its original sign-in time and
# absolute deadline survive rotation. Return the cookie only after commit.
pub fn rotate_session(conn :: borrow PgConn, token :: String) -> Option<IssuedSession>!String do
  case token_bytes(token) do
    None -> Ok(None)
    Some(previous) ->
      let (bytes, csrf) = mint_credentials()?
      let sql = "UPDATE public.sessions "
        <> "SET token_hash = decode($2, 'hex'), last_seen_at = greatest(last_seen_at, statement_timestamp())"
        <> active_session()
        <> " RETURNING floor(extract(epoch FROM (created_at - statement_timestamp())) + #{absolute_seconds()})::bigint AS max_age"
      let rows = Pg.query(conn, sql, [Crypto.sha256_hex(previous), Crypto.sha256_hex(bytes)])?
      case rows do
        [] -> Ok(None)
        row :: _ ->
          case String.to_int(Map.get(row, "max_age")) do
            Some(max_age) ->
              Ok(Some(IssuedSession {
                set_cookie: session_cookie(Bytes.to_hex(bytes), max_age),
                csrf_token: csrf
              }))
            None -> Err("invalid session expiry")
          end
      end
  end
end

pub fn invalidate_session(conn :: borrow PgConn, token :: String) -> Unit!String do
  case token_bytes(token) do
    None -> Ok(())
    Some(bytes) ->
      let _ = Pg.execute(conn,
        "DELETE FROM public.sessions WHERE token_hash = decode($1, 'hex')",
        [Crypto.sha256_hex(bytes)])?
      Ok(())
  end
end

pub fn invalidate_user_sessions(conn :: borrow PgConn, user_id :: String) -> Int!String do
  Pg.execute(conn, "DELETE FROM public.sessions WHERE user_id = $1::uuid", [user_id])
end

# Pass the trusted ingress client IP. Commit this check even when the later
# confirmation fails, so unsuccessful attempts also count.
pub fn allow_sign_in_attempt(conn :: borrow PgConn, client_ip :: String) -> Bool!String do
  let sql = "WITH client AS (SELECT host($1::inet)::inet AS ip) "
    <> "INSERT INTO public.sign_in_attempts AS bucket (client_ip, attempts) "
    <> "SELECT CASE WHEN ip <<= inet '::ffff:0:0/96' "
    <> "THEN inet '0.0.0.0' + (ip - inet '::ffff:0:0') ELSE ip END, ARRAY[statement_timestamp()] FROM client "
    <> "ON CONFLICT (client_ip) DO UPDATE SET attempts = ARRAY("
    <> "SELECT attempt FROM unnest(bucket.attempts || EXCLUDED.attempts) AS entries(attempt) "
    <> "WHERE attempt > statement_timestamp() - make_interval(secs => #{sign_in_window_seconds()}) ORDER BY attempt) "
    <> "WHERE cardinality(bucket.attempts) < #{sign_in_limit()} OR bucket.attempts[1] <= statement_timestamp() - make_interval(secs => #{sign_in_window_seconds()})"
  let affected = Pg.execute(conn, sql, [client_ip])?
  Ok(attempt_admitted(affected))
end

pub fn prune_sign_in_attempts(conn :: borrow PgConn) -> Int!String do
  Pg.execute(conn,
    "DELETE FROM public.sign_in_attempts WHERE attempts[cardinality(attempts)] <= statement_timestamp() - make_interval(secs => #{sign_in_window_seconds()})",
    [])
end
