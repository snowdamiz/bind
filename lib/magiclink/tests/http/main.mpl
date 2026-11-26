from MagicLink import (
  MagicLinkConfig,
  MagicLinkUse,
  VerifiedAddress,
  consume_magic_link,
  new_browser_nonce,
  prune_expired_magic_links
)
from MagicLinkRoutes import (
  MagicLinkAdmission,
  MagicLinkConfirmation,
  ConfirmedMagicLink,
  register_magic_link_routes
)
from Postmark import Postmark

fn issue_fixture_session(conn :: borrow PgConn, user_id :: String) -> Result<String, String> do
  let token = new_browser_nonce()?
  let _ = Pg.execute(conn,
    "INSERT INTO public.sessions (token_hash, user_id) VALUES (decode($1, 'hex'), $2::uuid)",
    [Crypto.sha256_hex(Bytes.from_hex(token)?), user_id])?
  let rows = Pg.query(conn, "SELECT fail::text FROM fixture_session_failure", [])?
  if Map.get(List.head(rows), "fail") == "true" do
    return Err("fixture rejected session issuance")
  end
  Ok("__Host-bind_session=#{token}; Path=/; Secure; HttpOnly; SameSite=Lax")
end

fn resolve_verified_fixture(pool :: PoolHandle,
  email :: String) -> Result<Option<VerifiedAddress>, String> do
  let rows = Pool.query(pool,
    "SELECT email, user_id::text FROM fixture_identities WHERE email = lower($1) AND verified",
    [email])?
  case rows do
    [row] -> Ok(Some(VerifiedAddress {
      email: Map.get(row, "email"),
      user_id: Map.get(row, "user_id")
    }))
    _ -> Ok(None)
  end
end

fn confirm_fixture(pool :: PoolHandle,
  token :: String,
  nonce :: Option<String>) -> Result<MagicLinkConfirmation, String> do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      case consume_magic_link(conn, token, nonce)? do
        MagicLinkUse.MagicLinkUsed(used) ->
          let address = used.address
          let rows = Pg.query(conn,
            "SELECT 1 FROM fixture_identities WHERE email = $1 AND user_id = $2::uuid AND verified FOR SHARE",
            [address.email, address.user_id])?
          case rows do
            [] -> Ok(MagicLinkConfirmation.EmailExpired)
            _ ->
              let cookie = issue_fixture_session(conn, address.user_id)?
              Ok(MagicLinkConfirmation.EmailSignedIn(ConfirmedMagicLink {
                set_cookie: cookie,
                return_to: used.return_to
              }))
          end
        MagicLinkUse.MagicLinkExpired -> Ok(MagicLinkConfirmation.EmailExpired)
        MagicLinkUse.MagicLinkOtherBrowser -> Ok(MagicLinkConfirmation.EmailOtherBrowser)
      end
    end)
end

fn run() -> Result<Unit, String> do
  let pool = Pool.open(Env.get("MAGICLINK_TEST_DATABASE_URL", ""), 1, 8, 2000)?
  let config = MagicLinkConfig {
    pool: pool,
    app_origin: "https://app.bind.example",
    template: File.read(Env.get("MAGICLINK_TEST_TEMPLATE", ""))?,
    support_email: "support@bind.example",
    provider: Postmark {
      endpoint: Env.get("MAGICLINK_TEST_PROVIDER", ""),
      server_token: "fixture-server-token",
      sender: "login@bind.example"
    }
  }
  let resolve = fn(email :: String) -> resolve_verified_fixture(pool, email) end
  let admit = fn(_request :: Request,
    _email :: String) -> Ok(MagicLinkAdmission.DeliverMagicLink) end
  let confirm = fn(_request :: Request,
    token :: String,
    nonce :: Option<String>) -> confirm_fixture(pool, token, nonce) end
  let prune = fn(_request :: Request) do
    case prune_expired_magic_links(pool) do
      Ok(count) -> HTTP.response(200, json { deleted: count })
      Err(_) -> HTTP.response(500, json { error: "prune_failed" })
    end
  end
  let health = fn(_request :: Request) -> HTTP.response(200, "ready") end
  Process.install_shutdown_signals()
  register_magic_link_routes(HTTP.router(), config, resolve, admit, confirm)
    |> HTTP.on_get("/healthz", health)
    |> HTTP.on_post("/prune", prune)
    |> HTTP.serve(Env.get_int("MAGICLINK_TEST_PORT", 0))
  Pool.close(pool)
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(error) ->
      io_eprintln(error)
      Process.exit(1)
  end
end
