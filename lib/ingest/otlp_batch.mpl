from Record import RawRecord, decode_ingest_record, encode_record
from Redact import Policy, ingest_policy
from ScrubRecord import checked_identity, scope_matches, scrub_record

pub type OtlpDecode = Fun(Bytes, Int, Int) -> Bytes!String

struct Rejected do
  oversize :: Int
  timestamp_out_of_range :: Int
  severity_out_of_range :: Int
end deriving(Json)

struct DecodeReport do
  accepted :: Int
  rejected :: Rejected
end deriving(Json)

pub struct OtlpBatch do
  records :: List<RawRecord>
  rejected :: Int
end

struct Normalized do
  record :: RawRecord
  bytes :: Int
end

pub fn decode_otlp_batch(wire :: Bytes,
  project_id :: Int,
  received_at_ns :: Int,
  allowed_env :: Option<String>,
  allowed_service :: Option<String>,
  decode :: OtlpDecode) -> OtlpBatch!(Int, String) do
  let decoded = case decode(wire, project_id, received_at_ns) do
    Ok(bytes) -> bytes
    Err("OTLP_DECODE_FAILED") -> return Err((400, "invalid OTLP log export"))
    Err("OTLP_INPUT_TOO_LARGE") -> return Err((413, "decoded request exceeds 1 MiB"))
    Err("OTLP_TOO_MANY_GROUPS") -> return Err((413,
      "export exceeds 4096 resource and scope groups"))
    Err("OTLP_TOO_MANY_RECORDS") -> return Err((413, "export exceeds 4096 log records"))
    Err("OTLP_OUTPUT_TOO_LARGE") -> return Err((413, "normalized export exceeds the byte limit"))
    Err(_) -> return Err((503, "unavailable"))
  end
  let text = case Bytes.to_utf8(decoded) do
    Ok(text) -> text
    Err(_) -> return Err((503, "unavailable"))
  end
  let lines = String.split(text, "\n")
  let report = case DecodeReport.from_json(List.head(lines)) do
    Ok(report) -> report
    Err(_) -> return Err((503, "unavailable"))
  end
  let native_rejected = report.rejected.oversize
    + report.rejected.timestamp_out_of_range
    + report.rejected.severity_out_of_range
  if report.accepted < 0
    || List.length(lines) != report.accepted + 2
    || List.get(lines, report.accepted + 1) != "" do
    return Err((503, "unavailable"))
  end
  let rows = List.take(List.drop(lines, 1), report.accepted)
  let policy = ingest_policy()
  let accepted = for line in rows do
    normalize_row(line, project_id, received_at_ns, allowed_env, allowed_service, policy)
  end
  let normalized = List.flat_map(accepted,
    fn outcome -> case outcome do
      Ok(row) -> [row]
      Err(_) -> []
    end end)
  let bytes = List.reduce(normalized, 512, fn total, row :: Normalized -> total + row.bytes end)
  if bytes > 8_000_000 do
    return Err((413, "normalized export exceeds the segment byte limit"))
  end
  let records = List.map(normalized, fn row :: Normalized -> row.record end)
  Ok(OtlpBatch {
    records: records,
    rejected: native_rejected + report.accepted - List.length(records)
  })
end

fn normalize_row(line :: String,
  project_id :: Int,
  received_at_ns :: Int,
  allowed_env :: Option<String>,
  allowed_service :: Option<String>,
  policy :: Policy) -> Normalized!String do
  let record = decode_ingest_record(line, project_id, received_at_ns)?
  if !scope_matches(allowed_env, record.env)
    || !scope_matches(allowed_service, record.service_name) do
    return Err("ingest key scope mismatch")
  end
  let _ = checked_identity(record.env, policy)?
  let _ = checked_identity(record.service_name, policy)?
  let _ = checked_identity(record.release, policy)?
  let safe = scrub_record(record, policy)?
  let bytes = Bytes.length(Bytes.from_utf8(encode_record(safe)?))
  if bytes > 65_536 do
    return Err("scrubbed record exceeds 64 KiB")
  end
  Ok(Normalized { record: safe, bytes: bytes + 1 })
end
