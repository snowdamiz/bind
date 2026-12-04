from EmailTemplate import render_template, email_content
from Postmark import Postmark, send_email, validate_postmark_token
from MagicLinkPolicy import link_lifetime_minutes, request_window_seconds, address_request_limit, client_request_limit, mailbox_allowed
from SessionPolicy import credential_hex_length, attempt_admitted

pub struct MagicLinkConfig do
  app_origin :: String
  template :: String
  support_email :: String
  provider :: Postmark
end

pub type ConsumedLink do
  Expired
  OtherBrowser
  Consumed(String, String)
end

pub fn normalize_mailbox(input :: String) -> String!String do
  let email = String.trim(input)
  let mailbox = ~r/^[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9.-]+$/
  if !mailbox_allowed(String.length(email), Regex.is_match(mailbox, email)) do
    return Err("invalid email address")
  end
  Ok(String.to_lower(email))
end

pub fn magic_link_from_environment(app_origin :: String) -> MagicLinkConfig!String do
  let https_origin = ~r/^https:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?$/
  if !Regex.is_match(https_origin, app_origin) do
    return Err("invalid magic link app origin")
  end
  let credentials = Env.get("CREDENTIALS_DIRECTORY", "")
  let token_file = Env.get("BIND_AUTH_POSTMARK_TOKEN_FILE", credentials <> "/email_api_key")
  let _ = validate_postmark_token(token_file)?
  let sender = normalize_mailbox(Env.get("BIND_AUTH_EMAIL_SENDER", ""))?
  let support = normalize_mailbox(Env.get("BIND_AUTH_SUPPORT_EMAIL", ""))?
  let endpoint = Env.get("BIND_AUTH_POSTMARK_ENDPOINT", "https://api.postmarkapp.com/email")
  if endpoint != "https://api.postmarkapp.com/email"
    && !Regex.is_match(~r/^http:\/\/127\.0\.0\.1:[0-9]{1,5}\/email$/, endpoint) do
    return Err("invalid Postmark endpoint")
  end
  let template = case File.read(Env.get("BIND_AUTH_EMAIL_TEMPLATE", "")) do
    Ok(contents) -> contents
    Err(_) -> return Err("magic link template unavailable")
  end
  Ok(MagicLinkConfig {
    app_origin: app_origin,
    template: template,
    support_email: support,
    provider: Postmark { endpoint: endpoint, token_file: token_file, sender: sender }
  })
end

pub fn random_credential() -> Bytes!String do
  case Crypto.random_bytes(32) do
    Ok(random) -> Ok(random)
    Err(_) -> Err("credential randomness unavailable")
  end
end

pub fn credential_hash(credential :: String) -> Option<String> do
  if !credential_hex_length(String.length(credential)) do
    return None
  end
  case Bytes.from_hex(credential) do
    Ok(value) when Bytes.to_hex(value) == credential -> Some(Crypto.sha256_hex(value))
    _ -> None
  end
end

fn charge_request(conn :: borrow PgConn, scope :: String, bucket :: String, limit :: Int) -> Bool!String do
  let sql = """
    INSERT INTO public.magic_link_request_attempts AS b (scope, bucket, attempts)
    VALUES ($1, $2, ARRAY[statement_timestamp()])
    ON CONFLICT (scope, bucket) DO UPDATE SET attempts = ARRAY(
      SELECT attempt FROM unnest(b.attempts || EXCLUDED.attempts) AS entries(attempt)
      WHERE attempt > statement_timestamp() - make_interval(secs => $4::int) ORDER BY attempt)
    WHERE cardinality(b.attempts) < $3::int
      OR b.attempts[1] <= statement_timestamp() - make_interval(secs => $4::int)
    """
  let affected = Pg.execute(conn, sql, [scope, bucket, "#{limit}", "#{request_window_seconds()}"])?
  Ok(attempt_admitted(affected))
end

pub fn admit_magic_request(pool :: PoolHandle, client_address :: String, email :: Option<String>) -> (Bool, Bool)!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let rows = Pg.query(conn, """
      WITH client AS (SELECT host($1::inet)::inet AS ip)
      SELECT host(CASE WHEN ip <<= inet '::ffff:0:0/96'
        THEN inet '0.0.0.0' + (ip - inet '::ffff:0:0') ELSE ip END) AS address FROM client
      """, [client_address])?
    let ip = Map.get(List.head(rows), "address")
    let admitted = charge_request(conn, "client", ip, client_request_limit())?
    if !admitted do
      return Ok((false, false))
    end
    case email do
      None -> Ok((true, false))
      Some(address) ->
        let address_admitted = charge_request(conn, "email", address, address_request_limit())?
        Ok((true, address_admitted))
    end
  end)
end

pub fn send_magic_link(pool :: PoolHandle, config :: MagicLinkConfig, email :: String, nonce :: String, path :: String) -> Unit!String do
  let nonce_hash = case credential_hash(nonce) do
    Some(value) -> value
    None -> return Err("invalid browser credential")
  end
  let token = random_credential()?
  let url = "#{config.app_origin}/login/confirm?token=#{Bytes.to_hex(token)}"
  let slots = %{
    "recipient_email" => email,
    "magic_link_url" => url,
    "expires_in_minutes" => "#{link_lifetime_minutes()}",
    "support_email" => config.support_email
  }
  let content = email_content(render_template(config.template, slots)?)?
  let _ = Pool.execute(pool, """
    INSERT INTO public.login_tokens (token_hash, nonce_hash, email, return_to, created_at, expires_at)
    VALUES (decode($1, 'hex'), decode($2, 'hex'), $3, $4, statement_timestamp(),
      statement_timestamp() + make_interval(mins => $5::int))
    """, [Crypto.sha256_hex(token), nonce_hash, email, path, "#{link_lifetime_minutes()}"])?
  send_email(config.provider, email, content)
end

pub fn consume_magic_link(conn :: borrow PgConn, token :: String, nonce :: Option<String>) -> ConsumedLink!String do
  let token_hash = case credential_hash(token) do
    None -> return Ok(Expired)
    Some(value) -> value
  end
  let nonce_hash = case nonce do
    None -> ""
    Some(value) -> Option.unwrap_or(credential_hash(value), "")
  end
  let rows = Pg.query(conn, """
    SELECT email, return_to, (nonce_hash = decode($2, 'hex'))::text AS browser_matches,
      (consumed_at IS NULL AND expires_at > clock_timestamp())::text AS active
    FROM public.login_tokens WHERE token_hash = decode($1, 'hex') FOR UPDATE
    """, [token_hash, nonce_hash])?
  case rows do
    [row] ->
      if Map.get(row, "active") != "true" do
        return Ok(Expired)
      end
      if Map.get(row, "browser_matches") != "true" do
        return Ok(OtherBrowser)
      end
      let changed = Pg.execute(conn, """
        UPDATE public.login_tokens SET consumed_at = statement_timestamp()
        WHERE token_hash = decode($1, 'hex') AND consumed_at IS NULL
          AND expires_at > statement_timestamp()
        """, [token_hash])?
      if attempt_admitted(changed) do
        Ok(Consumed(Map.get(row, "email"), Map.get(row, "return_to")))
      else
        Ok(Expired)
      end
    _ -> Ok(Expired)
  end
end

pub fn prune_expired_magic_links(pool :: PoolHandle) -> Int!String do
  Pool.execute(pool, "DELETE FROM public.login_tokens WHERE expires_at <= statement_timestamp()", [])
end

pub fn prune_magic_link_attempts(pool :: PoolHandle) -> Int!String do
  Pool.execute(pool, """
    DELETE FROM public.magic_link_request_attempts
    WHERE attempts[cardinality(attempts)] <= statement_timestamp() - make_interval(secs => $1::int)
    """, ["#{request_window_seconds()}"])
end
