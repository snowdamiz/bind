from LoadMeta import StreamKey, register_stream
from StreamIdentity import stream_key

fn authorized(request :: Request, token_digest :: Bytes) -> Bool do
  case Request.header(request, "Authorization") do
    Some(header) -> Bytes.secure_equals(Crypto.sha256(Bytes.from_utf8(header)), token_digest)
    None -> false
  end
end

fn registration_key(body :: String, shard :: Int) -> StreamKey!String do
  if Bytes.length(Bytes.from_utf8(body)) > 1024 do
    return Err("oversize stream registration")
  end
  let input = Json.parse(body)?
  let requested_shard = Json.as_int(Json.object_get(input, "shard")?)?
  if requested_shard != shard do
    return Err("stream registration shard mismatch")
  end
  let gateway = Json.as_string(Json.object_get(input, "gateway_id")?)?
  let boot = Json.as_string(Json.object_get(input, "boot_id")?)?
  stream_key(requested_shard, gateway, boot)
end

fn register(database_url :: String, key :: StreamKey) -> Int!String do
  let conn = Pg.connect(database_url)?
  let result = register_stream(conn, key)
  Pg.close(conn)
  result
end

fn response(status :: Int, body :: String) -> Response do
  HTTP.response_with_headers(status,
    body,
    %{"Content-Type" => "application/json", "Cache-Control" => "no-store"})
end

pub fn with_stream_registration(router :: Router,
  database_url :: String,
  token :: String,
  shard :: Int) -> Router do
  let digest = Crypto.sha256(Bytes.from_utf8("Bearer #{token}"))
  let handler = fn(request :: Request) do
    if !authorized(request, digest) do
      return response(401, json { error: "unauthorized" })
    end
    case registration_key(Request.body(request), shard) do
      Err(_) -> response(400, json { error: "invalid_stream_identity" })
      Ok(key) ->
        case register(database_url, key) do
          Ok(floor) -> response(200, json { flush_floor_ns: "#{floor}" })
          Err(_) -> response(503, json { error: "stream_registration_unavailable" })
        end
    end
  end
  HTTP.on_post(router, "/internal/streams/register", handler)
end
