from Health import serve_health
from LoaderMetrics import render_metrics
from ShardLoader import ShardConfig, run_shard
from StreamRegistration import with_stream_registration

actor claim_shard(config :: ShardConfig, request_writes :: Bool) do
  case run_shard(config, request_writes) do
    Ok(_) -> ()
    Err(reason) ->
      io_eprintln("loader: #{reason}")
      Process.exit(1)
  end
end

fn required_int(name :: String, default :: String, minimum :: Int, maximum :: Int) -> Int!String do
  case String.to_int(Env.get(name, default)) do
    Some(value) ->
      if value >= minimum && value <= maximum do
        Ok(value)
      else
        Err("invalid #{name}")
      end
    None -> Err("invalid #{name}")
  end
end

fn loader_credential(directory :: String, name :: String, fixture_env :: String) -> String do
  if directory == "" do
    return Env.get(fixture_env, "")
  end
  case File.read("#{directory}/#{name}") do
    Ok(contents) -> String.trim(contents)
    Err(_) -> ""
  end
end

fn run(database_url :: String,
  registration_url :: String,
  token :: String,
  credential_dir :: String) -> Unit!String do
  let port = required_int("HTTP_PORT", "8083", 1, 65535)?
  let shard = required_int("BIND_SHARD_ID", "0", 0, 2147483647)?
  let request_writes = case Env.get("BIND_LOADER_REQUEST_WRITES", "false") do
    "true" -> true
    "false" -> false
    _ -> return Err("invalid BIND_LOADER_REQUEST_WRITES")
  end
  let hosted_fixture = case Env.get("BIND_LOADER_HOSTED_FIXTURE", "false") do
    "true" -> true
    "false" -> false
    _ -> return Err("invalid BIND_LOADER_HOSTED_FIXTURE")
  end
  if hosted_fixture && (!request_writes || credential_dir != "") do
    return Err("hosted loading requires an explicit disposable write launcher")
  end
  let retire_payloads = case Env.get("BIND_LOADER_RETIRE_PAYLOADS", "false") do
    "true" -> true
    "false" -> false
    _ -> return Err("invalid BIND_LOADER_RETIRE_PAYLOADS")
  end
  if (registration_url == "") != (token == "") do
    return Err("stream registration requires both database URL and token")
  end
  if request_writes && database_url == "" do
    return Err("load processing requires a loader database credential")
  end
  if retire_payloads && database_url == "" do
    return Err("payload retirement requires a loader database credential")
  end
  if Env.get("NOTIFY_SOCKET", "") != "" && database_url == "" do
    return Err("systemd readiness requires a loader database credential")
  end
  Process.install_shutdown_signals()
  if database_url != "" do
    let tls = case Env.get("BIND_OBJECT_STORE_TLS", "true") do
      "true" -> true
      "false" -> false
      _ -> return Err("invalid BIND_OBJECT_STORE_TLS")
    end
    let host = Env.get("BIND_OBJECT_STORE_HOST", "")
    if !tls && (credential_dir != "" || !String.starts_with(host, "127.0.0.1:")) do
      return Err("object-store discovery requires TLS outside loopback fixtures")
    end
    if hosted_fixture && tls do
      return Err("hosted loading requires a loopback fixture store")
    end
    let access = loader_credential(credential_dir,
      "r2_segments_access_key_id",
      "BIND_OBJECT_STORE_ACCESS_KEY")
    let secret = loader_credential(credential_dir,
      "r2_segments_secret_access_key",
      "BIND_OBJECT_STORE_SECRET_KEY")
    if access == "" || secret == "" do
      return Err("object-store discovery requires its access and signing credentials")
    end
    let config = ShardConfig {
      shard_id: shard,
      database_url: database_url,
      host: host,
      bucket: Env.get("BIND_OBJECT_STORE_BUCKET", ""),
      region: Env.get("BIND_OBJECT_STORE_REGION", "auto"),
      access_key: access,
      secret_key: secret,
      use_tls: tls,
      hosted_fixture: hosted_fixture,
      retire_payloads: retire_payloads
    }
    let _ = spawn(claim_shard, config, request_writes)
  end
  let health = fn(_request :: Request) -> HTTP.response(200,
    json { status: "ok", name: "loader" }) end
  let router = HTTP.on_get(HTTP.router(), "/healthz", health)
  let router = if database_url != "" do
    HTTP.on_get(router,
      "/metrics",
      fn(_request :: Request) -> render_metrics(database_url, shard) end)
  else
    router
  end
  let router = if registration_url != "" do
    with_stream_registration(router, registration_url, token, shard)
  else
    router
  end
  HTTP.serve(router, port)
  if Process.shutdown_requested() do
    Ok(())
  else
    Err("HTTP server stopped")
  end
end

fn main() do
  let credential_dir = Env.get("CREDENTIALS_DIRECTORY", "")
  let database_url = loader_credential(credential_dir,
    "loader_database_url",
    "BIND_LOADER_DATABASE_URL")
  let registration_url = loader_credential(credential_dir,
    "stream_register_database_url",
    "BIND_STREAM_REGISTER_DATABASE_URL")
  let token = loader_credential(credential_dir,
    "stream_register_token",
    "BIND_STREAM_REGISTER_TOKEN")
  if database_url == ""
    && registration_url == ""
    && token == ""
    && Env.get("NOTIFY_SOCKET", "") == ""
    && Env.get("BIND_LOADER_REQUEST_WRITES", "false") == "false"
    && Env.get("BIND_LOADER_HOSTED_FIXTURE", "false") == "false"
    && Env.get("BIND_LOADER_RETIRE_PAYLOADS", "false") == "false" do
    serve_health("loader", 8083)
  else
    case run(database_url, registration_url, token, credential_dir) do
      Ok(_) -> ()
      Err(reason) ->
        io_eprintln("loader: #{reason}")
        Process.exit(1)
    end
  end
end
