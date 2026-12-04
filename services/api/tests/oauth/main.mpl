from AuthGithub import github_router
from GithubProvider import GithubOAuth

fn run() -> Unit!String do
  let origin = Env.get("BIND_FIXTURE_GITHUB_PROVIDER", "")
  if !Regex.is_match(~r/^http:\/\/127\.0\.0\.1:[0-9]{1,5}$/, origin) do
    return Err("fixture provider must be loopback")
  end
  let config = GithubOAuth {
    app_origin: Env.get("BIND_FIXTURE_APP_ORIGIN", ""),
    callback_url: Env.get("BIND_FIXTURE_API_ORIGIN", "") <> "/v1/auth/github/callback",
    client_id: "fixture-oauth-client",
    client_secret_file: Env.get("BIND_FIXTURE_CLIENT_FILE", ""),
    authorize_url: origin <> "/login/oauth/authorize",
    token_url: origin <> "/login/oauth/access_token",
    api_url: origin
  }
  let pool = Pool.open(Env.get("BIND_FIXTURE_DB", ""), 1, 4, 5000)?
  let address = fn(_request :: Request) do Ok("127.0.0.1") end
  let router = github_router(pool, config, address)
  Process.install_shutdown_signals()
  HTTP.serve_tls_on(router, "127.0.0.1", Env.get_int("BIND_FIXTURE_API_PORT", 0),
    Env.get("BIND_FIXTURE_CERT", ""), Env.get("BIND_FIXTURE_KEY", ""))
  Pool.close(pool)
  if !Process.shutdown_requested() do
    return Err("fixture TLS server stopped unexpectedly")
  end
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(_) ->
      io_eprintln("OAuth fixture failed")
      Process.exit(1)
  end
end
