from Health import serve_health
from LoadMeta import LoaderLease
from ShardLoader import ShardConfig, run_shard
from StreamRegistration import with_stream_registration
from Writer import prepared_write_processor

fn claim_only(_lease :: LoaderLease) -> Unit!String = Ok(())

actor claim_shard(config :: ShardConfig, request_writes :: Bool) do
  let processor = if request_writes do
    prepared_write_processor(config.database_url)
  else
    claim_only
  end
  case run_shard(config, processor) do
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

fn run(database_url :: String, registration_url :: String, token :: String) -> Unit!String do
  let port = required_int("HTTP_PORT", "8083", 1, 65535)?
  let shard = required_int("BIND_SHARD_ID", "0", 0, 2147483647)?
  let request_writes = case Env.get("BIND_LOADER_REQUEST_WRITES", "false") do
    "true" -> true
    "false" -> false
    _ -> return Err("invalid BIND_LOADER_REQUEST_WRITES")
  end
  if (registration_url == "") != (token == "") do
    return Err("stream registration requires both database URL and token")
  end
  Process.install_shutdown_signals()
  if database_url != "" do
    let tls = case Env.get("BIND_OBJECT_STORE_TLS", "true") do
      "true" -> true
      "false" -> false
      _ -> return Err("invalid BIND_OBJECT_STORE_TLS")
    end
    let secret = Env.get("BIND_OBJECT_STORE_SECRET_KEY", "")
    if secret == "" do
      return Err("BIND_OBJECT_STORE_SECRET_KEY is required for discovery")
    end
    let config = ShardConfig {
      shard_id: shard,
      database_url: database_url,
      host: Env.get("BIND_OBJECT_STORE_HOST", ""),
      bucket: Env.get("BIND_OBJECT_STORE_BUCKET", ""),
      region: Env.get("BIND_OBJECT_STORE_REGION", "auto"),
      access_key: Env.get("BIND_OBJECT_STORE_ACCESS_KEY", ""),
      secret_key: secret,
      use_tls: tls
    }
    let _ = spawn(claim_shard, config, request_writes)
  end
  let health = fn(_request :: Request) -> HTTP.response(200,
    json { status: "ok", name: "loader" }) end
  let router = HTTP.on_get(HTTP.router(), "/healthz", health)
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
  let database_url = Env.get("BIND_LOADER_DATABASE_URL", "")
  let registration_url = Env.get("BIND_STREAM_REGISTER_DATABASE_URL", "")
  let token = Env.get("BIND_STREAM_REGISTER_TOKEN", "")
  if database_url == "" && registration_url == "" && token == "" do
    serve_health("loader", 8083)
  else
    case run(database_url, registration_url, token) do
      Ok(_) -> ()
      Err(reason) ->
        io_eprintln("loader: #{reason}")
        Process.exit(1)
    end
  end
end
