from Record import (
  decode_ingest_record,
  decode_segment_record,
  encode_record
)
from RecordJson import (
  JsonValue,
  encode_json_value,
  parse_json_value
)

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(message) -> panic(message)
  end
end

fn minimal_record() -> String do
  """{"project_id":42,"env":"prod","service":"checkout","release":"r1","ts":1700000000000000001,"observed_ts":1700000000000000053,"severity":0,"attrs":{}}"""
end

fn with_body(value :: String) -> String do
  String.replace(minimal_record(), "\"attrs\":{}", "\"body\":" <> value <> ",\"attrs\":{}")
end

test("round-trips all §6 record fields and preserves dynamic value types and precision") do
  verify(round_trip_full_record())
end

fn round_trip_full_record() -> Unit!String do
  let wire = """
    {"project_id":42,"env":"prod","service":"checkout","release":"r1","ts":1700000000000000001,"observed_ts":1700000000000000053,"severity":24,
    "body":{"message":"order paid","items":[null,-1,true,{"precise":0.100000000000000000001,"huge":1e1200}],"exact":184467440737095516160},
    "tpl":{"strings":["order "," paid ",""],"args":[{"id":"α"},18446744073709551615]},
    "callsite":{"file":"src/pay.ts","line":142,"column":7,"function":"pay"},
    "attrs":{"otel.scope.name":"checkout","path":"a/b"},
    "trace_id":"000000000000000000000000000000ab","span_id":"00000000000000cd",
    "edge":{"template":"tpl_01JD8Q2M4K","parser_version":3,"fields":{"ok":true,"cents":1299.00000000000000001,"null":null,"tags":["new"]}}}
    """
  let record = (decode_segment_record(wire))?
  assert_eq(record.project_id, 42)
  assert_eq(record.env, "prod")
  assert_eq(record.service_name, "checkout")
  assert_eq(record.release, "r1")
  assert_eq(record.ts, 1700000000000000001)
  assert_eq(record.observed_ts, 1700000000000000053)
  assert_eq(record.severity, 24)
  let body = Option.ok_or(record.body, "expected a present value")?
  assert_eq((encode_json_value(body))?,
    """{"message":"order paid","items":[null,-1,true,{"precise":0.100000000000000000001,"huge":1e1200}],"exact":184467440737095516160}""")
  let tpl = Option.ok_or(record.tpl, "expected a present value")?
  assert_eq(tpl.strings, ["order ", " paid ", ""])
  assert_eq((encode_json_value(JsonArray(tpl.args)))?, """[{"id":"α"},18446744073709551615]""")
  let callsite = Option.ok_or(record.callsite, "expected a present value")?
  assert_eq(callsite.file, "src/pay.ts")
  assert_eq(callsite.line, 142)
  assert_eq(callsite.column, Some(7))
  assert_eq(callsite.function, Some("pay"))
  assert_eq(record.attrs, %{"otel.scope.name" => "checkout", "path" => "a/b"})
  assert_eq(record.trace_id, Some("000000000000000000000000000000ab"))
  assert_eq(record.span_id, Some("00000000000000cd"))
  let edge = Option.ok_or(record.edge, "expected a present value")?
  assert_eq(edge.template, "tpl_01JD8Q2M4K")
  assert_eq(edge.parser_version, 3)
  assert_eq((encode_json_value(JsonObject(Map.to_list(edge.fields))))?,
    """{"ok":true,"cents":1299.00000000000000001,"null":null,"tags":["new"]}""")
  let canonical = (encode_record(record))?
  assert_eq(canonical, String.replace(wire, "\n", ""))
  assert_eq((encode_record((decode_segment_record(canonical))?))?, canonical)
  Ok(())
end

test("round-trips each JSON body kind and distinguishes missing body from null") do
  verify(round_trip_body_kinds())
end

fn round_trip_body_kinds() -> Unit!String do
  let missing = (decode_segment_record(minimal_record()))?
  case missing.body do
    None -> assert(true)
    Some(_) -> assert(false)
  end
  assert_eq((encode_record(missing))?, minimal_record())
  let bodies = [
    "null",
    """ "escaped \\n text \\" α" """,
    "true",
    "false",
    "-0",
    "1E+9999",
    "[]",
    "{}",
    "[1,\"text\",null,true]",
    """{"nested":{"x":1,"x":2}}"""
  ]
  for body in bodies do
    let wire = with_body(String.trim(body))
    let decoded = (decode_segment_record(wire))?
    assert_eq((encode_json_value(Option.ok_or(decoded.body, "expected a present value")?))?,
      String.trim(body))
    assert_eq((encode_record(decoded))?, wire)
  end
  Ok(())
end

test("accepts strict edge records and an OpenTelemetry callsite with only file and line") do
  verify(round_trip_strict_edge())
end

fn round_trip_strict_edge() -> Unit!String do
  let suffix = """"callsite":{"file":"main.swift","line":19},"attrs":{},"edge":{"template":"tpl_edge","parser_version":1,"fields":{"active":true}}"""
  let wire = String.replace(minimal_record(), """"attrs":{}""", suffix)
  let record = (decode_segment_record(wire))?
  case record.body do
    None -> assert(true)
    Some(_) -> assert(false)
  end
  let callsite = Option.ok_or(record.callsite, "expected a present value")?
  assert_eq(callsite.column, None)
  assert_eq(callsite.function, None)
  assert_eq((encode_record(record))?, wire)
  Ok(())
end

test("ingest uses the authenticated project and gateway receive time") do
  verify(check_ingest_authority())
end

fn check_ingest_authority() -> Unit!String do
  let spoofed = String.replace(minimal_record(), "\"project_id\":42", "\"project_id\":999")
  let wire_without_identity = String.replace(spoofed, "\"project_id\":999,", "")
  let wire_without_authority = String.replace(wire_without_identity,
    "\"observed_ts\":1700000000000000053,",
    "")
  let normalized = (decode_ingest_record(spoofed, 7, 1700000000000000054))?
  assert_eq(normalized.project_id, 7)
  assert_eq(normalized.observed_ts, 1700000000000000054)
  assert_eq(normalized.ts, 1700000000000000001)
  let without_authority = (decode_ingest_record(wire_without_authority, 7, 1700000000000000054))?
  assert_eq((encode_record(without_authority))?, (encode_record(normalized))?)
  assert(Result.is_err(decode_segment_record(wire_without_authority)))
  assert_eq((decode_segment_record(spoofed))?.project_id, 999)
  Ok(())
end

test("rejects malformed fields and refuses numbers that would change metadata") do
  verify(check_metadata())
end

fn check_metadata() -> Unit!String do
  let minimum = String.replace(minimal_record(),
    "\"ts\":1700000000000000001",
    "\"ts\":-9223372036854775808")
  let bounds = String.replace(minimum,
    "\"observed_ts\":1700000000000000053",
    "\"observed_ts\":9223372036854775807")
  assert_eq((encode_record((decode_segment_record(bounds))?))?, bounds)
  let invalid_fields = [
    ("\"severity\":0", "\"severity\":25"),
    ("\"severity\":0", "\"severity\":-1"),
    ("\"severity\":0", "\"severity\":0.00000000000000000001"),
    ("\"ts\":1700000000000000001", "\"ts\":1700000000000000001.0"),
    ("\"ts\":1700000000000000001", "\"ts\":9223372036854775808"),
    ("\"attrs\":{}", """ "attrs":{"count":2} """),
    ("\"attrs\":{}", """ "attrs":{"dup":"1","dup":"2"} """),
    ("\"attrs\":{}", """ "attrs":{},"tpl":{"strings":[1],"args":[]} """),
    ("\"attrs\":{}", """ "attrs":{},"edge":{"template":"tpl_x","parser_version":2,"fields":[]} """),
    ("\"attrs\":{}", """ "attrs":{},"trace_id":false """),
    ("\"project_id\":42", """ "project_id":42,"project_id":33 """)
  ]
  for pair in invalid_fields do
    let (original, replacement) = pair
    assert(Result.is_err(decode_segment_record(String.replace(minimal_record(),
      original,
      replacement))))
  end
  assert(Result.is_err(encode_json_value(JsonNumber("0,\"project_id\":123"))))
  Ok(())
end

test("validates JSON syntax and emits one NDJSON line for multiline Unicode input") do
  verify(check_json_syntax())
end

fn check_json_syntax() -> Unit!String do
  let invalid = [
    "",
    "0 1",
    "1.",
    "+1",
    "00",
    "[1,]",
    "{\"a\":1,}",
    "{1:true}",
    "{\"a\" 1}",
    "\"bad\\x\"",
    "\"literal\nnewline\"",
    "null\0",
    "true "
  ]
  for wire in invalid do
    assert(Result.is_err(parse_json_value(wire)))
  end
  let source = """
    {
      "α": [ true, "quote: \\"; newline: \\n; nul: \\u0000" ],
      "escaped \\u006bey": "\\uD83D\\uDE00"
    }
    """
  let compact = (encode_record((decode_segment_record(with_body(source)))?))?
  assert(not String.contains(compact, "\n"))
  assert_eq(compact,
    with_body("""{"α":[true,"quote: \\"; newline: \\n; nul: \\u0000"],"escaped key":"😀"}"""))
  Ok(())
end

test("round-trips a wide array and bounds recursive JSON nesting") do
  verify(check_json_limits())
end

fn check_json_limits() -> Unit!String do
  let wide = "[" <> String.repeat("0,", 16383) <> "0]"
  let wire = with_body(wide)
  assert_eq((encode_record((decode_segment_record(wire))?))?, wire)
  let nested = String.repeat("[", 128) <> "null" <> String.repeat("]", 128)
  let parsed = (parse_json_value(nested))?
  assert_eq((encode_json_value(parsed))?, nested)
  assert(Result.is_err(parse_json_value("[" <> nested <> "]")))
  assert(Result.is_err(encode_json_value(JsonArray([parsed]))))
  Ok(())
end
