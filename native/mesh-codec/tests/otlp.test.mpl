from Bindings.Codec import otlp_decode_logs
from Record import decode_segment_record
from RecordJson import JsonValue

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn require_error(result :: Bytes!String) -> String do
  case result do
    Ok(_) -> panic("expected an OTLP decode error")
    Err(message) -> message
  end
end

fn official_log_export() -> Bytes do
  # Binary export of the official v1.8.0 example, also checked by Rust.
  let hex = "0a88030a1e0a1c0a0c736572766963652e6e616d65120c0a0a6d792e7365727669636512e5020a410a0a6d792e6c6962"
    <> "726172791205312e302e301a2c0a126d792e73636f70652e61747472696275746512160a14736f6d652073636f706520"
    <> "617474726962757465129f020900eb3af5faeb6f15100a1a0b496e666f726d6174696f6e2a140a124578616d706c6520"
    <> "6c6f67207265636f726432210a10737472696e672e617474726962757465120d0a0b736f6d6520737472696e6732170a"
    <> "11626f6f6c65616e2e6174747269627574651202100132130a0d696e742e6174747269627574651202180a321d0a1064"
    <> "6f75626c652e6174747269627574651209211283c0caa1ed834032270a0f61727261792e61747472696275746512142a"
    <> "120a060a046d616e790a080a0676616c75657332310a0d6d61702e6174747269627574651220321e0a1c0a0c736f6d65"
    <> "2e6d61702e6b6579120c0a0a736f6d652076616c75654a105b8efff798038103d269b633813fc60c5208eee19b7ec3c1"
    <> "b1745900eb3af5faeb6f15"
  case Bytes.from_hex(hex) do
    Ok(bytes) -> bytes
    Err(_) -> panic("invalid hex fixture")
  end
end

test("OTLP static ABI returns the report and a usable RawRecord") do
  let response = require(otlp_decode_logs(official_log_export(), 42, 1544712660300000123))
  let lines = String.split(require(Bytes.to_utf8(response)), "\n")
  assert_eq(List.length(lines), 3)
  assert_eq(List.get(lines, 0),
    """{"accepted":1,"rejected":{"oversize":0,"timestamp_out_of_range":0,"severity_out_of_range":0}}""")
  let record = require(decode_segment_record(List.get(lines, 1)))
  assert_eq(record.project_id, 42)
  assert_eq(record.service_name, "my.service")
  assert_eq(record.ts, 1544712660300000000)
  assert_eq(record.observed_ts, 1544712660300000123)
  assert_eq(record.body, Some(JsonString("Example log record")))
  assert_eq(record.trace_id, Some("5b8efff798038103d269b633813fc60c"))
  assert_eq(record.span_id, Some("eee19b7ec3c1b174"))
  assert_eq(Map.get(record.attrs, "map.attribute"), """{"some.map.key":"some value"}""")
  assert_eq(List.get(lines, 2), "")
end

test("OTLP static ABI returns stable malformed and oversize errors") do
  let malformed = require(Bytes.from_hex("0a020a"))
  let oversize = require(Result.map_err(Bytes.repeat(0, 1048577),
    fn _ -> "could not build fixture" end))
  assert_eq(require_error(otlp_decode_logs(malformed, 42, 17)), "OTLP_DECODE_FAILED")
  assert_eq(require_error(otlp_decode_logs(oversize, 42, 17)), "OTLP_INPUT_TOO_LARGE")
end

test("OTLP static ABI counts rejected records and still returns accepted rows") do
  let payload = require(Bytes.from_hex("0a081206120210191200"))
  let response = require(otlp_decode_logs(payload, 42, 17))
  let lines = String.split(require(Bytes.to_utf8(response)), "\n")
  assert_eq(List.length(lines), 3)
  assert_eq(List.get(lines, 0),
    """{"accepted":1,"rejected":{"oversize":0,"timestamp_out_of_range":0,"severity_out_of_range":1}}""")
  let record = require(decode_segment_record(List.get(lines, 1)))
  assert_eq(record.severity, 0)
  assert_eq(record.ts, 17)
end
