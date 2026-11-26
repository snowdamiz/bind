from Record import RawRecord
from SdkBatch import (
  BatchError,
  decode_sdk_batch
)

pub struct KeyGrant do
  key_id :: String
  project_id :: Int
  env :: Option<String>
  service_name :: Option<String>
end

pub interface KeySnapshot do
  fn lookup_key(self, sha256_hex :: String) -> Option<KeyGrant>!String
end

pub struct IngestBatch do
  key :: KeyGrant
  batch_id :: String
  records :: List<RawRecord>
  dropped :: Int
  wire_bytes :: Int
end

pub type DurableReceipt do
  Committed
end

pub interface DurableSink do
  fn persist_batch(self, batch :: IngestBatch) -> DurableReceipt!String
end

pub fn register_batch_route<K, S>(router :: Router,
  keys :: K,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String) -> Router where K: KeySnapshot, S: DurableSink do
  HTTP.on_post(router,
    "/v1/batch",
    fn request -> handle_batch(request, keys, sink, decode_gzip) end)
end

pub fn handle_batch<K, S>(request :: Request,
  keys :: K,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String) -> Response where K: KeySnapshot, S: DurableSink do
  let received_at_ns = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  case bearer_token(Request.header(request, "Authorization")) do
    None -> unauthorized()
    Some(token) ->
      case keys.lookup_key(Crypto.sha256_hex(Bytes.from_utf8(token))) do
        Err(_) -> unavailable()
        Ok(None) -> unauthorized()
        Ok(Some(grant)) ->
          receive_batch(request, grant, sink, decode_gzip, received_at_ns)
      end
  end
end

fn bearer_token(header :: Option<String>) -> Option<String> do
  case header do
    None
    Some(value) ->
      case Regex.captures(~r/\ABearer +([A-Za-z0-9._~+\/-]+=*)\z/i, value) do
        None
        Some(parts) -> Some(List.get(parts, 1))
      end
  end
end

fn unauthorized() -> Response do
  HTTP.response_with_headers(401, json { error: "unauthorized" }, %{"WWW-Authenticate" => "Bearer"})
end

fn unavailable() -> Response do
  HTTP.response_with_headers(503, json { error: "unavailable" }, %{"Retry-After" => "5"})
end

fn request_error(status :: Int, message :: String) -> Response do
  HTTP.response(status, json { error: message })
end

fn json_content_type(request :: Request) -> Bool do
  case Request.header(request, "Content-Type") do
    None -> false
    Some(value) ->
      let media_type = List.head(String.split(value, ";"))
      String.to_lower(String.trim(media_type)) == "application/json"
  end
end

fn decoded_body(request :: Request,
  wire :: Bytes,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String) -> Bytes!(Int, String) do
  let limit = 1_048_576
  let encoding = case Request.header(request, "Content-Encoding") do
    None -> "identity"
    Some(value) -> String.to_lower(String.trim(value))
  end
  case encoding do
    "identity" -> Ok(wire)
    "gzip" ->
      if Bytes.length(wire) > 262_144 do
        return Err((413, "gzip request exceeds 256 KiB"))
      end
      case decode_gzip(wire, limit) do
        Ok(decoded)
        Err("GZIP_OUTPUT_TOO_LARGE") -> Err((413, "decoded request exceeds 1 MiB"))
        Err("GZIP_DECODE_FAILED") -> Err((400, "invalid gzip body"))
        Err(_) -> Err((503, "unavailable"))
      end
    _ -> Err((415, "unsupported Content-Encoding"))
  end
end

fn receive_batch<S>(request :: Request,
  grant :: KeyGrant,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String,
  received_at_ns :: Int) -> Response where S: DurableSink do
  if !json_content_type(request) do
    return request_error(415, "expected application/json")
  end
  let wire = Request.body_bytes(request)
  case decoded_body(request, wire, decode_gzip) do
    Err((503, _)) -> unavailable()
    Err((status, message)) -> request_error(status, message)
    Ok(decoded) ->
      if Bytes.length(decoded) > 1_048_576 do
        return request_error(413, "decoded request exceeds 1 MiB")
      end
      case Bytes.to_utf8(decoded) do
        Err(_) -> request_error(400, "expected a UTF-8 body")
        Ok(body) -> persist_decoded(body, Bytes.length(wire), grant, sink, received_at_ns)
      end
  end
end

fn persist_decoded<S>(body :: String,
  wire_bytes :: Int,
  grant :: KeyGrant,
  sink :: S,
  received_at_ns :: Int) -> Response where S: DurableSink do
  case decode_sdk_batch(body, grant.project_id, received_at_ns, grant.env, grant.service_name) do
    Err(ScopeDenied) -> request_error(403, "ingest key does not allow this environment or service")
    Err(InvalidBatch) -> request_error(400, "invalid batch")
    Err(UnsupportedEdge) -> request_error(400, "edge capture is unsupported")
    Err(RecordTooLarge) -> request_error(413, "record exceeds 64 KiB")
    Err(BatchTooLarge) -> request_error(413, "batch exceeds 500 records")
    Err(ScrubFailed) -> request_error(400, "record could not be scrubbed")
    Ok(decoded) ->
      let batch = IngestBatch {
        key: grant,
        batch_id: decoded.batch_id,
        records: decoded.records,
        dropped: decoded.dropped,
        wire_bytes: wire_bytes
      }
      case sink.persist_batch(batch) do
        Ok(Committed) -> HTTP.response(200, json { status: "ok" })
        Err(_) -> unavailable()
      end
  end
end
