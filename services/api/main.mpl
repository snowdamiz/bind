from Health import serve_health
from Port import valid_port
from AuthGithub import github_router
from GithubProvider import github_oauth_from_environment
from MagicLink import magic_link_from_environment
from AuthEmail import register_email_auth

fn serve_auth(github_enabled :: Bool, email_enabled :: Bool) -> Unit!String do
  let port = Option.unwrap_or(String.to_int(Env.get("HTTP_PORT", "8082")), 0)
  if !valid_port(port) do
    return Err("HTTP_PORT must be an integer from 1 to 65535")
  end
  let app_origin = Env.get("BIND_APP_ORIGIN", "")
  let github_config = if github_enabled do
    Some(github_oauth_from_environment(app_origin, Env.get("BIND_API_ORIGIN", ""))?)
  else
    None
  end
  let credentials = Env.get("CREDENTIALS_DIRECTORY", "")
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  if credentials == "" || ip_header == "" do
    return Err("Sign-in requires runtime credential directory and trusted ingress address header")
  end
  let database_url = case File.read(credentials <> "/auth_database_url") do
    Ok(value) -> String.trim(value)
    Err(_) -> return Err("auth database credential unavailable")
  end
  if database_url == "" do
    return Err("auth database credential is empty")
  end
  let pool = case Pool.open(database_url, 1, 8, 2000) do
    Ok(handle) -> handle
    Err(_) -> return Err("auth database connection failed")
  end
  let address = fn(request :: Request) do
    case Request.header(request, ip_header) do
      Some(ip) -> Ok(ip)
      None -> Err("trusted ingress client address missing")
    end
  end
  let router = case github_config do
    Some(config) -> github_router(pool, config, address)
    None -> HTTP.router() |> HTTP.on_get("/healthz", fn(_request :: Request) -> HTTP.response(200, json { status: "ok", name: "api" }) end)
  end
  let router = if email_enabled do
    let config = magic_link_from_environment(app_origin)?
    register_email_auth(router, pool, config, address)
  else
    router
  end
  Process.install_shutdown_signals()
  HTTP.serve_tls_on(router, Env.get("HTTP_BIND_ADDRESS", "::"), port,
    credentials <> "/tls_certificate_pem", credentials <> "/tls_private_key_pem")
  Pool.close(pool)
  if !Process.shutdown_requested() do
    return Err("API TLS server stopped unexpectedly")
  end
  Ok(())
end

fn main() do
  let github_enabled = Env.get("BIND_GITHUB_OAUTH_CLIENT_ID", "") != ""
  let email_enabled = Env.get("BIND_AUTH_EMAIL_SENDER", "") != ""
  if !github_enabled && !email_enabled do
    serve_health("api", 8082)
  else
    case serve_auth(github_enabled, email_enabled) do
      Ok(_) -> ()
      Err(error) ->
        io_eprintln("api: #{error}")
        Process.exit(1)
    end
  end
end
