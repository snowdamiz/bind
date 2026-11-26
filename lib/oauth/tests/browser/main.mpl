from GithubOauth import register_github_oauth_routes, prune_github_oauth_states
from GithubIdentity import resolve_github_user
from GithubProvider import GithubOAuth, VerifiedGithubIdentity, github_oauth_from_environment

fn fixture_session(conn :: borrow PgConn,
  identity :: VerifiedGithubIdentity,
  cookie :: Option<String>) -> String!String do
  let user_id = resolve_github_user(conn, identity)?
  let token = case Crypto.random_bytes(32) do
    Ok(bytes) -> Bytes.to_hex(bytes)
    Err(_) -> return Err("fixture session randomness unavailable")
  end
  let _ = Pg.execute(conn,
    "INSERT INTO public.sessions (token_hash, user_id) VALUES (sha256(convert_to($1, 'UTF8')), $2::uuid)",
    [token, user_id])?
  if identity.email == "rollback@example.test" do
    return Err("fixture session issuance failed")
  end
  if cookie != None
    && !String.contains(Option.unwrap_or(cookie, ""), "__Host-bind_github_oauth=") do
    return Err("fixture did not receive browser cookie")
  end
  Ok("__Host-bind_session=#{token}; Path=/; Secure; HttpOnly; SameSite=Lax")
end

fn serve() -> Unit!String do
  let pool = Pool.open(Env.get("BIND_OAUTH_TEST_DATABASE_URL", ""), 1, 8, 5000)?
  let origin = Env.get("BIND_OAUTH_TEST_PROVIDER_ORIGIN", "")
  let github = github_oauth_from_environment(Env.get("BIND_OAUTH_TEST_APP_ORIGIN", ""),
    Env.get("BIND_OAUTH_TEST_API_ORIGIN", ""))?
  let config = GithubOAuth {
    app_origin: github.app_origin,
    callback_url: github.callback_url,
    client_id: github.client_id,
    client_secret_file: github.client_secret_file,
    authorize_url: origin <> "/login/oauth/authorize",
    token_url: origin <> "/login/oauth/access_token",
    api_url: origin
  }
  let issue_session = fn(identity :: VerifiedGithubIdentity,
    cookie :: Option<String>) do Repo.transaction(pool,
    fn(conn :: borrow PgConn) do fixture_session(conn, identity, cookie) end) end
  let allow_confirmation = fn(request :: Request) do
    let _ = Pool.execute(pool, "INSERT INTO public.fixture_confirmation_checks DEFAULT VALUES", [])?
    Ok(Request.header(request, "X-Fixture-Rate-Limit") != Some("deny"))
  end
  let prune = fn(_request :: Request) do
    case prune_github_oauth_states(pool) do
      Ok(count) -> HTTP.response(200, "#{count}")
      Err(_) -> HTTP.response(500, "")
    end
  end
  let router = register_github_oauth_routes(HTTP.router(),
    pool,
    config,
    allow_confirmation,
    issue_session)
    |> HTTP.on_post("/__fixture/prune", prune)
  Process.install_shutdown_signals()
  HTTP.serve_tls(router,
    Env.get_int("BIND_OAUTH_TEST_API_PORT", 8443),
    Env.get("BIND_OAUTH_TEST_CERT", ""),
    Env.get("BIND_OAUTH_TEST_KEY", ""))
  Pool.close(pool)
  Ok(())
end

fn main() do
  case serve() do
    Ok(_) -> ()
    Err(error) -> io_eprintln(error)
  end
end
