from MagicLink import MagicLinkConfig, MagicLinkUse, VerifiedAddress, consume_magic_link
from MagicLinkRoutes import (
  MagicLinkAdmission,
  MagicLinkConfirmation,
  ConfirmedMagicLink,
  register_magic_link_routes
)
from Session import allow_sign_in_attempt, issue_session, read_session_cookie

# Set the header only when a trusted ingress replaces it and controls access to the API listener.
fn client_ip(request :: Request, header :: String) -> Result<String, String> do
  if header == "" do
    return Ok("127.0.0.1")
  end
  case Request.header(request, header) do
    Some(ip) -> Ok(ip)
    None -> Err("trusted ingress client address is missing")
  end
end

pub fn allow_confirmation(pool :: PoolHandle,
  header :: String,
  request :: Request) -> Result<Bool, String> do
  let ip = client_ip(request, header)?
  Repo.transaction(pool, fn(conn :: borrow PgConn) -> allow_sign_in_attempt(conn, ip) end)
end

fn record_email_request(conn :: borrow PgConn,
  kind :: String,
  bucket :: String) -> Result<Bool, String> do
  let rows = Pg.execute(conn,
    """
    WITH client AS (SELECT CASE WHEN $1 = 'ip' THEN host(($2::text)::inet)::inet END AS ip)
    INSERT INTO public.magic_link_request_limits AS counter (kind, bucket, attempts)
    SELECT $1, CASE WHEN ip <<= inet '::ffff:0:0/96' THEN host(inet '0.0.0.0' + (ip - inet '::ffff:0:0'))
                    WHEN ip IS NOT NULL THEN host(ip) ELSE $2 END, ARRAY[statement_timestamp()]
    FROM client
    ON CONFLICT (kind, bucket) DO UPDATE SET attempts = ARRAY(
        SELECT attempt FROM unnest(counter.attempts || EXCLUDED.attempts) AS entries(attempt)
        WHERE attempt > statement_timestamp() - interval '1 hour' ORDER BY attempt
    )
    WHERE cardinality(counter.attempts) < CASE WHEN $1 = 'ip' THEN 20 ELSE 5 END
       OR counter.attempts[1] <= statement_timestamp() - interval '1 hour'
    """,
    [kind, bucket])?
  Ok(rows == 1)
end

fn admit_email(pool :: PoolHandle,
  header :: String,
  request :: Request,
  email :: String) -> Result<MagicLinkAdmission, String> do
  let ip = client_ip(request, header)?
  let email_hash = Crypto.sha256_hex(Bytes.from_utf8(String.to_lower(email)))
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      if !record_email_request(conn, "ip", ip)? do
        return Ok(MagicLinkAdmission.LimitMagicLinkRequest)
      end
      if record_email_request(conn, "email", email_hash)? do
        Ok(MagicLinkAdmission.DeliverMagicLink)
      else
        Ok(MagicLinkAdmission.SuppressMagicLink)
      end
    end)
end

fn resolve_email(pool :: PoolHandle, email :: String) -> Result<Option<VerifiedAddress>, String> do
  let rows = Pool.query(pool,
    """
    SELECT user_id::text, min(email COLLATE "C") AS email
    FROM public.identities
    WHERE email_verified AND lower(email COLLATE "C") = lower($1 COLLATE "C")
    GROUP BY user_id
    LIMIT 2
    """,
    [email])?
  case rows do
    [row] -> Ok(Some(VerifiedAddress {
      user_id: Map.get(row, "user_id"),
      email: Map.get(row, "email")
    }))
    _ -> Ok(None)
  end
end

fn email_still_verified(conn :: borrow PgConn,
  address :: VerifiedAddress) -> Result<Bool, String> do
  let rows = Pg.query(conn,
    """
    SELECT user_id::text
    FROM public.identities
    WHERE email_verified AND lower(email COLLATE "C") = lower($1 COLLATE "C")
    FOR SHARE
    """,
    [address.email])?
  Ok(List.length(rows) > 0
    && List.all(rows, fn(row) -> Map.get(row, "user_id") == address.user_id end))
end

fn confirm_email(pool :: PoolHandle,
  header :: String,
  request :: Request,
  token :: String,
  nonce :: Option<String>) -> Result<MagicLinkConfirmation, String> do
  if !allow_confirmation(pool, header, request)? do
    return Ok(MagicLinkConfirmation.EmailConfirmationLimited)
  end
  let previous = read_session_cookie(Request.header(request, "Cookie"))
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      case consume_magic_link(conn, token, nonce)? do
        MagicLinkUse.MagicLinkUsed(used) ->
          if !email_still_verified(conn, used.address)? do
            return Ok(MagicLinkConfirmation.EmailExpired)
          end
          let session = issue_session(conn, used.address.user_id, previous)?
          Ok(MagicLinkConfirmation.EmailSignedIn(ConfirmedMagicLink {
            set_cookie: session.set_cookie,
            return_to: used.return_to
          }))
        MagicLinkUse.MagicLinkExpired -> Ok(MagicLinkConfirmation.EmailExpired)
        MagicLinkUse.MagicLinkOtherBrowser -> Ok(MagicLinkConfirmation.EmailOtherBrowser)
      end
    end)
end

pub fn register_email_auth(router :: Router,
  config :: MagicLinkConfig,
  ip_header :: String) -> Router do
  let pool = config.pool
  let resolve = fn(email :: String) -> resolve_email(pool, email) end
  let admit = fn(request :: Request, email :: String) -> admit_email(pool,
    ip_header,
    request,
    email) end
  let confirm = fn(request :: Request,
    token :: String,
    nonce :: Option<String>) -> confirm_email(pool, ip_header, request, token, nonce) end
  register_magic_link_routes(router, config, resolve, admit, confirm)
end
