from Health import serve_health
from Port import valid_port
from AuthGithub import github_router
from GithubProvider import github_oauth_from_environment

fn serve_github() -> Unit!String do
  let port = Option.unwrap_or(String.to_int(Env.get("HTTP_PORT", "8082")), 0)
  if !valid_port(port) do
    return Err("HTTP_PORT must be an integer from 1 to 65535")
  end
  let config = github_oauth_from_environment(Env.get("BIND_APP_ORIGIN", ""),
    Env.get("BIND_API_ORIGIN", ""))?
  let credentials = Env.get("CREDENTIALS_DIRECTORY", "")
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  if credentials == "" || ip_header == "" do
    return Err("OAuth requires runtime credential directory and trusted ingress address header")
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
  let router = github_router(pool, config, address)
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
  if Env.get("BIND_GITHUB_OAUTH_CLIENT_ID", "") == "" do
    serve_health("api", 8082)
  else
    case serve_github() do
      Ok(_) -> ()
      Err(error) ->
        io_eprintln("api: #{error}")
        Process.exit(1)
    end
  end
end
