from RecordJson import JsonValue
from ParserRuntime.Scan import ParserCapture
from ParserRuntime.Transform import (
  FieldType,
  FieldValue,
  FieldResult,
  Transform,
  default_context,
  parse_field
)

fn parse_json_text(text :: String, target :: FieldType, tail :: List<Transform>) -> FieldResult do
  parse_field(CapturedText(text), target, [Cast(JsonType)] ++ tail, default_context())
end

fn expect_string(result :: FieldResult, wanted :: String) do
  case result do
    Parsed(StringValue(actual)) -> assert_eq(actual, wanted)
    _ -> panic("expected parsed string")
  end
end

fn expect_failure(result :: FieldResult, wanted :: String) do
  case result do
    ParseFailure(actual) -> assert_eq(actual, wanted)
    _ -> panic("expected parse failure")
  end
end

test("explicit JSON stringify normalizes strings and whitespace without rounding nested numbers") do
  let raw = " { \"\\u006b\\/\" : [9007199254740993, 1.0000000000000001, \"\\u0061\\/\\\\\\/\\u000B\\u001F\\u2028\\u2029\\uD83D\\uDE00\\u0022\\\\u0041\", {\"x\":false, \"y\": null}] } "
  let expected = "{\"k/\":[9007199254740993,1.0000000000000001,\"a/\\\\/\\u000b\\u001f  😀\\\"\\\\u0041\",{\"x\":false,\"y\":null}]}"
  expect_string(parse_json_text(raw, StringType, [Cast(StringType)]), expected)
  expect_string(parse_json_text(raw, StringType, [Cast(JsonType), Cast(StringType)]), expected)
  expect_failure(parse_json_text(raw, StringType, []), "type_mismatch")
end

test("parsed JSON scalar types stay distinct until explicit string cast") do
  expect_string(parse_json_text("true", StringType, [Cast(StringType)]), "true")
  expect_string(parse_json_text("null", StringType, [Cast(StringType)]), "null")
  expect_string(parse_json_text("\"1\"", StringType, [Cast(StringType)]), "\"1\"")
  expect_string(parse_json_text("9007199254740993", StringType, [Cast(StringType)]), "9007199254740993")
  expect_failure(parse_json_text("\"1\"", IntType, [Cast(IntType)]), "cast_failed")
  expect_failure(parse_json_text("\"1\"", StringType, []), "type_mismatch")
  expect_string(parse_field(CapturedValue(JsonString("1")), StringType, [Cast(StringType)], default_context()), "1")
end

test("explicit JSON calendar and IP diagnostics do not change typed or implicit conversions") do
  expect_failure(parse_json_text("\"2026-12-02T00:00:00Z\"", TimestampType, [ParseTime("iso8601")]), "invalid_time")
  expect_failure(parse_json_text("\"192.0.2.1\"", StringType, [MaskIp]), "invalid_ip")
  expect_failure(parse_json_text("\"2026-12-02T00:00:00Z\"", TimestampType, []), "type_mismatch")
  expect_failure(parse_field(CapturedValue(JsonBool(true)), TimestampType, [ParseTime("iso8601")], default_context()), "type_mismatch")
  expect_failure(parse_field(CapturedValue(JsonBool(true)), StringType, [MaskIp], default_context()), "type_mismatch")
end

test("JSON serialization cannot expose escaped inner markers in duplicate object members") do
  case parse_json_text("{\"v\":\"\\u003cemail:~aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa>\",\"v\":\"public\"}", StringType, [Cast(StringType)]) do
    Redacted(token) -> assert_eq(token, "<redacted>")
    _ -> panic("expected inner marker redaction")
  end
end
