from EmailTemplate import render_template, email_content
from Postmark import Postmark, send_email

pub struct MagicLinkConfig do
  pool :: PoolHandle
  app_origin :: String
  template :: String
  support_email :: String
  provider :: Postmark
end

pub struct VerifiedAddress do
  user_id :: String
  email :: String
end

pub type ResolveVerifiedAddress = Fun(String) -> Result<Option<VerifiedAddress>, String>

pub struct UsedMagicLink do
  address :: VerifiedAddress
  return_to :: String
end

pub type MagicLinkUse do
  MagicLinkUsed(UsedMagicLink)
  MagicLinkOtherBrowser
  MagicLinkExpired
end

pub fn single_address(email :: String) -> Bool do
  let mailbox = ~r/^[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9.-]+$/
  String.length(email) <= 254 && Regex.is_match(mailbox, email)
end

pub fn safe_return_to(path :: String) -> String do
  let unsafe_character = ~r/[\x00-\x20\x7f\\]/
  let path_part = List.head(String.split(List.head(String.split(path, "?")), "#"))
  let ambiguous_path = ~r/^(?:\/\/|\/%(?:2f|5c))|\/(?:\.|%2e){1,2}(?:\/|$)/i
  if String.length(path) <= 2048
    && String.starts_with(path, "/")
    && !Regex.is_match(unsafe_character, path)
    && !Regex.is_match(ambiguous_path, path_part) do
    path
  else
    "/"
  end
end

fn random_credential() -> Result<Bytes, String> do
  case Crypto.random_bytes(32) do
    Ok(random)
    Err(_) -> Err("credential randomness unavailable")
  end
end

pub fn new_browser_nonce() -> Result<String, String> do
  Ok(Bytes.to_hex(random_credential()?))
end

fn hash_credential(credential :: String) -> Option<String> do
  if String.length(credential) != 64 do
    return None
  end
  case Bytes.from_hex(credential) do
    Ok(value) ->
      if Bytes.to_hex(value) == credential do
        Some(Crypto.sha256_hex(value))
      else
        None
      end
    Err(_) -> None
  end
end

pub fn valid_browser_nonce(nonce :: String) -> Bool do
  case hash_credential(nonce) do
    Some(_) -> true
    None -> false
  end
end

pub fn send_magic_link(config :: MagicLinkConfig,
  email :: String,
  nonce :: String,
  return_to :: String,
  resolve_verified :: ResolveVerifiedAddress) -> Result<Unit, String> do
  let email = String.trim(email)
  if !single_address(email) do
    return Ok(())
  end
  case hash_credential(nonce) do
    None -> Err("invalid browser nonce")
    Some(nonce_hash) ->
      case resolve_verified(email)? do
        None -> Ok(())
        Some(address) ->
          if !single_address(address.email) do
            return Err("invalid verified address")
          end
          let origin = ~r/^https:\/\/[a-zA-Z0-9.-]+(:[0-9]+)?$/
          if !Regex.is_match(origin, config.app_origin) do
            return Err("invalid app origin")
          end
          let token = random_credential()?
          let link_url = "#{config.app_origin}/login/confirm?token=#{Bytes.to_hex(token)}"
          let slots = %{
            "recipient_email" => address.email,
            "magic_link_url" => link_url,
            "expires_in_minutes" => "15",
            "support_email" => config.support_email
          }
          let content = email_content(render_template(config.template, slots)?)?
          let _ = Pool.execute(config.pool,
            """
            INSERT INTO public.login_tokens (token_hash, nonce_hash, user_id, email, return_to, created_at, expires_at)
            VALUES (decode($1, 'hex'), decode($2, 'hex'), $3::uuid, $4, $5,
                    statement_timestamp(), statement_timestamp() + interval '15 minutes')
            """,
            [
              Crypto.sha256_hex(token),
              nonce_hash,
              address.user_id,
              address.email,
              safe_return_to(return_to)
            ])?
          send_email(config.provider, address.email, content)
      end
  end
end

# Call inside the session transaction. An issuance error must roll back the deletion.
pub fn consume_magic_link(conn :: borrow PgConn,
  token :: String,
  nonce :: Option<String>) -> Result<MagicLinkUse, String> do
  case hash_credential(token) do
    None -> Ok(MagicLinkExpired)
    Some(token_hash) ->
      let nonce_hash = case nonce do
        Some(value) -> case hash_credential(value) do
          Some(hash) -> hash
          None -> ""
        end
        None -> ""
      end
      let rows = Pg.query(conn,
        """
        DELETE FROM public.login_tokens
        WHERE token_hash = decode($1, 'hex') AND nonce_hash = decode($2, 'hex')
          AND expires_at > clock_timestamp()
        RETURNING user_id::text AS user_id, email, return_to, (expires_at > clock_timestamp())::text AS valid
        """,
        [token_hash, nonce_hash])?
      case rows do
        [row] ->
          # Check again after a possible wait on the row lock.
          if Map.get(row, "valid") == "true" do
            Ok(MagicLinkUsed(UsedMagicLink {
              address: VerifiedAddress {
                user_id: Map.get(row, "user_id"),
                email: Map.get(row, "email")
              },
              return_to: safe_return_to(Map.get(row, "return_to"))
            }))
          else
            Ok(MagicLinkExpired)
          end
        _ ->
          let other_browser = Pg.query(conn,
            """
            SELECT 1 FROM public.login_tokens
            WHERE token_hash = decode($1, 'hex') AND nonce_hash <> decode($2, 'hex')
              AND expires_at > clock_timestamp()
            """,
            [token_hash, nonce_hash])?
          case other_browser do
            [] -> Ok(MagicLinkExpired)
            _ -> Ok(MagicLinkOtherBrowser)
          end
      end
  end
end

pub fn prune_expired_magic_links(pool :: PoolHandle) -> Result<Int, String> do
  Pool.execute(pool,
    "DELETE FROM public.login_tokens WHERE expires_at <= statement_timestamp()",
    [])
end
