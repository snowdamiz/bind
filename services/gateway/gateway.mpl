from Bindings.Codec import (
  gzip_decode,
  otlp_decode_logs,
  otlp_decode_json_logs,
  otlp_protobuf_response
)
from GatewayBatch import sdk_retry_sink, start_grouped_sink_with_clock, stop_grouped_sink
from Health import serve_health
from Ingest import OtlpCodecs, register_batch_route, register_otlp_route
from ObjectStore import open_store, close_store
from PgKeySnapshot import start_pg_key_snapshot
from StreamRegistrar import http_registrar

struct IngestConfig do
  pg_url :: String
  reg_origin :: String
  reg_token :: String
  endpoint :: String
  bucket :: String
  access_key :: String
  secret :: String
  gateway_id :: String
end

fn credential(name :: String, development_env :: String) -> String do
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if directory == "" do
    return Env.get(development_env, "")
  end
  case File.read("#{directory}/#{name}") do
    Ok(value) -> String.trim(value)
    Err(_) -> ""
  end
end

fn ingest_config() -> Option<IngestConfig> do
  let config = IngestConfig {
    pg_url: credential("gateway_pg_url", "BIND_GATEWAY_PG_URL"),
    reg_origin: Env.get("BIND_LOADER_REGISTER_ORIGIN", ""),
    reg_token: credential("stream_register_token", "BIND_STREAM_REGISTER_TOKEN"),
    endpoint: Env.get("BIND_R2_ENDPOINT", ""),
    bucket: Env.get("BIND_R2_SEGMENTS_BUCKET", ""),
    access_key: credential("r2_segments_access_key_id", "BIND_R2_ACCESS_KEY_ID"),
    secret: credential("r2_segments_secret_access_key", "BIND_R2_SECRET_ACCESS_KEY"),
    gateway_id: Env.get("BIND_GATEWAY_ID", "")
  }
  if List.contains([
      config.pg_url,
      config.reg_origin,
      config.reg_token,
      config.endpoint,
      config.bucket,
      config.access_key,
      config.secret,
      config.gateway_id
    ],
    "") do
    None
  else
    Some(config)
  end
end

fn parse_int(name :: String, default :: String) -> Int!String do
  case String.to_int(Env.get(name, default)) do
    Some(value) -> Ok(value)
    None -> Err("invalid #{name}")
  end
end

fn serve_ingest(config :: IngestConfig, retry_clock :: Fun() -> Int) -> Unit!String do
  let port = parse_int("HTTP_PORT", "8081")?
  let shards = parse_int("BIND_SHARD_COUNT", "1")?
  if port < 1 || port > 65535 do
    return Err("HTTP_PORT must be an integer from 1 to 65535")
  end
  let registrar = http_registrar(config.reg_origin, config.reg_token)?
  let tls = String.starts_with(config.endpoint, "https://")
  if !tls && !String.starts_with(config.endpoint, "http://") do
    return Err("invalid segments bucket endpoint")
  end
  let host = String.slice(config.endpoint,
    if tls do
      8
    else
      7
    end,
    String.length(config.endpoint))
  let store = open_store(host,
    config.bucket,
    Env.get("BIND_R2_REGION", "auto"),
    config.access_key,
    tls)?
  Process.install_shutdown_signals()
  let sink = start_grouped_sink_with_clock(store,
    config.secret,
    config.gateway_id,
    shards,
    registrar,
    retry_clock)?
  let router = HTTP.on_get(HTTP.router(),
    "/healthz",
    fn _ -> HTTP.response(200, json { status: "ok", name: "gateway" }) end)
  let keys = start_pg_key_snapshot(config.pg_url)
  let router = register_batch_route(router, keys, sdk_retry_sink(sink), gzip_decode)
  let otlp = OtlpCodecs {
    protobuf: otlp_decode_logs,
    json_logs: otlp_decode_json_logs,
    protobuf_response: otlp_protobuf_response
  }
  HTTP.serve(register_otlp_route(router, keys, sink, gzip_decode, otlp), port)
  let closed = stop_grouped_sink(sink)
  close_store(store)
  if !Process.shutdown_requested() do
    return Err("gateway stopped without a shutdown request")
  end
  closed
end

pub fn serve_gateway(retry_clock :: Fun() -> Int) do
  case ingest_config() do
    None -> serve_health("gateway", 8081)
    Some(config) ->
      case serve_ingest(config, retry_clock) do
        Ok(_) -> ()
        Err(error) ->
          io_eprintln("gateway: #{error}")
          Process.exit(1)
      end
  end
end
