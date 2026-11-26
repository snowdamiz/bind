from OtlpBatch import OtlpDecode, decode_otlp_batch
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

type IngestError = (Int, String)

struct DecodedExport do
  batch :: Option<IngestBatch>
  rejected :: Int
end

struct IngestTransport do
  content_type_error :: Option<String>
  decode :: Fun(Bytes, KeyGrant, Int, Int) -> DecodedExport!IngestError
  respond :: Fun(Int, String, Int) -> Response
end

pub struct OtlpCodecs do
  protobuf :: OtlpDecode
  json_logs :: OtlpDecode
  protobuf_response :: Fun(Bytes, Int, Int) -> Bytes!String
end

pub fn register_otlp_route<K, S>(router :: Router,
  keys :: K,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String,
  codecs :: OtlpCodecs) -> Router where K: KeySnapshot, S: DurableSink do
  HTTP.on_post(router,
    "/otlp/v1/logs",
    fn request -> handle_otlp(request, keys, sink, decode_gzip, codecs) end)
end

pub fn handle_batch<K, S>(request :: Request,
  keys :: K,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String) -> Response where K: KeySnapshot, S: DurableSink do
  let content_type_error = if request_media_type(request) == "application/json" do
    None
  else
    Some("expected application/json")
  end
  handle_ingest(request,
    keys,
    sink,
    decode_gzip,
    IngestTransport {
      content_type_error: content_type_error,
      decode: decode_sdk_export,
      respond: sdk_response
    })
end

fn handle_otlp<K, S>(request :: Request,
  keys :: K,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String,
  codecs :: OtlpCodecs) -> Response where K: KeySnapshot, S: DurableSink do
  let media_type = request_media_type(request)
  let protobuf = media_type == "application/x-protobuf"
  let content_type_error = if protobuf || media_type == "application/json" do
    None
  else
    Some("expected application/x-protobuf or application/json")
  end
  let decoder = if protobuf do
    codecs.protobuf
  else
    codecs.json_logs
  end
  handle_ingest(request,
    keys,
    sink,
    decode_gzip,
    IngestTransport {
      content_type_error: content_type_error,
      decode: fn body, grant, received_at_ns, wire_bytes -> decode_otlp_export(body,
        grant,
        received_at_ns,
        wire_bytes,
        decoder) end,
      respond: fn status, message, rejected -> otlp_response(status,
        message,
        rejected,
        protobuf,
        codecs.protobuf_response) end
    })
end

fn handle_ingest<K, S>(request :: Request,
  keys :: K,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String,
  transport :: IngestTransport) -> Response where K: KeySnapshot, S: DurableSink do
  let received_at_ns = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  let grant = case authenticate(request, keys) do
    Err((status, message)) -> return transport.respond(status, message, 0)
    Ok(grant) -> grant
  end
  case transport.content_type_error do
    Some(message) -> return transport.respond(415, message, 0)
    None -> ()
  end
  let wire = Request.body_bytes(request)
  case decode_and_persist(request,
    wire,
    grant,
    sink,
    decode_gzip,
    transport.decode,
    received_at_ns) do
    Err((status, message)) -> transport.respond(status, message, 0)
    Ok(rejected) -> transport.respond(200, "", rejected)
  end
end

fn authenticate<K>(request :: Request, keys :: K) -> KeyGrant!IngestError where K: KeySnapshot do
  case bearer_token(Request.header(request, "Authorization")) do
    None -> Err((401, "unauthorized"))
    Some(token) ->
      case keys.lookup_key(Crypto.sha256_hex(Bytes.from_utf8(token))) do
        Err(_) -> Err((503, "unavailable"))
        Ok(None) -> Err((401, "unauthorized"))
        Ok(Some(grant)) ->
          if grant.project_id < 1 || grant.project_id > 4_294_967_295 do
            Err((503, "unavailable"))
          else
            Ok(grant)
          end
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

fn response_headers(status :: Int) -> Map<String, String> do
  case status do
    401 -> %{"WWW-Authenticate" => "Bearer"}
    503 -> %{"Retry-After" => "5"}
    _ -> Map.new()
  end
end

fn sdk_response(status :: Int, message :: String, _rejected :: Int) -> Response do
  if status == 200 do
    HTTP.response(200, json { status: "ok" })
  else
    HTTP.response_with_headers(status, json { error: message }, response_headers(status))
  end
end

fn otlp_response(status :: Int,
  message :: String,
  rejected :: Int,
  protobuf :: Bool,
  encode_protobuf :: Fun(Bytes, Int, Int) -> Bytes!String) -> Response do
  let media_type = if protobuf do
    "application/x-protobuf"
  else
    "application/json"
  end
  let headers = Map.put(response_headers(status), "Content-Type", media_type)
  let detail = if rejected > 0 do
    "Some log records exceeded ingest limits, were invalid, or did not match the ingest key scope"
  else
    message
  end
  if protobuf do
    case encode_protobuf(Bytes.from_utf8(detail), status, rejected) do
      Ok(body) -> HTTP.response_bytes_with_headers(status, body, headers)
      Err(_) -> HTTP.response_bytes_with_headers(503,
        Bytes.empty(),
        Map.put(response_headers(503), "Content-Type", "application/x-protobuf"))
    end
  else if status != 200 do
    HTTP.response_with_headers(status, json { message: detail }, headers)
  else if rejected > 0 do
    let partial = json { rejectedLogRecords: String.from(rejected), errorMessage: detail }
    HTTP.response_with_headers(200, json { partialSuccess: partial }, headers)
  else
    HTTP.response_with_headers(200, "{}", headers)
  end
end

fn request_media_type(request :: Request) -> String do
  case Request.header(request, "Content-Type") do
    None -> ""
    Some(value) ->
      let media_type = List.head(String.split(value, ";"))
      String.to_lower(String.trim(media_type))
  end
end

fn decoded_body(request :: Request,
  wire :: Bytes,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String) -> Bytes!IngestError do
  let limit = 1_048_576
  let encoding = case Request.header(request, "Content-Encoding") do
    None -> "identity"
    Some(value) -> String.to_lower(String.trim(value))
  end
  case encoding do
    "identity" ->
      if Bytes.length(wire) > limit do
        Err((413, "decoded request exceeds 1 MiB"))
      else
        Ok(wire)
      end
    "gzip" ->
      if Bytes.length(wire) > 262_144 do
        return Err((413, "gzip request exceeds 256 KiB"))
      end
      case decode_gzip(wire, limit) do
        Ok(decoded) ->
          if Bytes.length(decoded) > limit do
            Err((413, "decoded request exceeds 1 MiB"))
          else
            Ok(decoded)
          end
        Err("GZIP_OUTPUT_TOO_LARGE") -> Err((413, "decoded request exceeds 1 MiB"))
        Err("GZIP_DECODE_FAILED") -> Err((400, "invalid gzip body"))
        Err(_) -> Err((503, "unavailable"))
      end
    _ -> Err((415, "unsupported Content-Encoding"))
  end
end

fn decode_and_persist<S>(request :: Request,
  wire :: Bytes,
  grant :: KeyGrant,
  sink :: S,
  decode_gzip :: Fun(Bytes, Int) -> Bytes!String,
  decode :: Fun(Bytes, KeyGrant, Int, Int) -> DecodedExport!IngestError,
  received_at_ns :: Int) -> Int!IngestError where S: DurableSink do
  let body = decoded_body(request, wire, decode_gzip)?
  let export = decode(body, grant, received_at_ns, Bytes.length(wire))?
  case export.batch do
    None -> Ok(export.rejected)
    Some(batch) ->
      case sink.persist_batch(batch) do
        Ok(Committed) -> Ok(export.rejected)
        Err(_) -> Err((503, "unavailable"))
      end
  end
end

fn decode_sdk_export(wire :: Bytes,
  grant :: KeyGrant,
  received_at_ns :: Int,
  wire_bytes :: Int) -> DecodedExport!IngestError do
  let body = case Bytes.to_utf8(wire) do
    Err(_) -> return Err((400, "expected a UTF-8 body"))
    Ok(body) -> body
  end
  case decode_sdk_batch(body, grant.project_id, received_at_ns, grant.env, grant.service_name) do
    Err(ScopeDenied) -> Err((403, "ingest key does not allow this environment or service"))
    Err(InvalidBatch) -> Err((400, "invalid batch"))
    Err(UnsupportedEdge) -> Err((400, "edge capture is unsupported"))
    Err(RecordTooLarge) -> Err((413, "record exceeds 64 KiB"))
    Err(BatchTooLarge) -> Err((413, "batch exceeds 500 records"))
    Err(ScrubFailed) -> Err((400, "record could not be scrubbed"))
    Ok(decoded) ->
      let batch = IngestBatch {
        key: grant,
        batch_id: decoded.batch_id,
        records: decoded.records,
        dropped: decoded.dropped,
        wire_bytes: wire_bytes
      }
      Ok(DecodedExport { batch: Some(batch), rejected: 0 })
  end
end

fn decode_otlp_export(body :: Bytes,
  grant :: KeyGrant,
  received_at_ns :: Int,
  wire_bytes :: Int,
  decode :: OtlpDecode) -> DecodedExport!IngestError do
  let export = decode_otlp_batch(body,
    grant.project_id,
    received_at_ns,
    grant.env,
    grant.service_name,
    decode)?
  if List.length(export.records) == 0 do
    if export.rejected > 0 do
      return Err((400,
        "all #{export.rejected} log records were rejected by ingest limits, validation, or key scope"))
    end
    return Ok(DecodedExport { batch: None, rejected: 0 })
  end
  let batch = IngestBatch {
    key: grant,
    batch_id: Crypto.uuid4(),
    records: export.records,
    dropped: 0,
    wire_bytes: wire_bytes
  }
  Ok(DecodedExport { batch: Some(batch), rejected: export.rejected })
end
