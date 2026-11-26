import Bindings.Codec
import Grouping

fn record_count(decoded :: Bytes) -> Int!String do
  let text = Bytes.to_utf8(decoded)?
  let body = Json.parse(text)?
  let records = Json.object_get(body, "records")?
  let count = Json.array_length(records)?
  if count == 0 do
    Err("records must be nonempty")
  else
    Ok(count)
  end
end

fn acknowledge(gate :: Grouping.Gate,
  shard :: Int,
  wire :: Int,
  decoded :: Bytes,
  count :: Int) -> Response do
  let size = Bytes.length(decoded)
  let ack = if shard < 0 do
    Ok(Grouping.Ack {
      group_id: 0,
      reason: "regular",
      group_bytes: 0,
      group_count: 0,
      node_held: 0,
      open_ns: 0,
      flush_ns: 0
    })
  else
    Grouping.hold(gate, shard, size)
  end
  case ack do
    Ok(group) ->
      HTTP.response(200,
        json {
          wire_bytes: wire,
          decoded_bytes: size,
          records: count,
          sha256: Crypto.sha256_hex(decoded),
          group_id: group.group_id,
          reason: group.reason,
          group_bytes: group.group_bytes,
          group_count: group.group_count,
          node_held: group.node_held,
          open_ns: group.open_ns,
          flush_ns: group.flush_ns
        })
    Err(error) ->
      HTTP.response_with_headers(503, json { error: error }, Map.put(Map.new(), "Retry-After", "1"))
  end
end

fn ingest(gate :: Grouping.Gate, request :: Request, shard :: Int) -> Response do
  let body = Request.body_bytes(request)
  let wire = Bytes.length(body)
  if Request.header(request, "Content-Encoding") != Some("gzip") do
    HTTP.response(415, json { error: "expected gzip" })
  else if wire != 65_536 do
    HTTP.response(400, json { error: "expected 64 KiB on wire" })
  else
    case Codec.gzip_decode(body, 131_072) do
      Ok(decoded) ->
        case record_count(decoded) do
          Ok(count) -> acknowledge(gate, shard, wire, decoded, count)
          Err(_) -> HTTP.response(400, json { error: "invalid records JSON" })
        end
      Err("GZIP_OUTPUT_TOO_LARGE") -> HTTP.response(413,
        json { error: "decoded size limit exceeded" })
      Err(_) -> HTTP.response(400, json { error: "invalid gzip" })
    end
  end
end

fn regular(gate :: Grouping.Gate, request :: Request) -> Response do
  ingest(gate, request, -1)
end

fn grouped(gate :: Grouping.Gate, request :: Request) -> Response do
  case Request.param(request, "shard") do
    Some(value) ->
      case String.to_int(value) do
        Some(shard) when shard >= 0 && shard < 8 -> ingest(gate, request, shard)
        _ -> HTTP.response(400, json { error: "invalid shard" })
      end
    None -> HTTP.response(400, json { error: "missing shard" })
  end
end

fn health(_request :: Request) -> Response do
  HTTP.response(200, "bind-gateway-gate")
end

fn serve(gate :: Grouping.Gate) do
  let router = HTTP.router()
    |> HTTP.on_get("/healthz", health)
    |> HTTP.on_post("/regular", fn(request) -> regular(gate, request) end)
    |> HTTP.on_post("/grouped/:shard", fn(request) -> grouped(gate, request) end)
  HTTP.serve(router, Env.get_int("GATE_MESH_PORT", 0))
end

fn main() do
  Process.install_shutdown_signals()
  case Grouping.start() do
    Ok(gate) -> serve(gate)
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
