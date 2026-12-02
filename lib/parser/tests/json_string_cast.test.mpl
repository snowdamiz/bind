from RecordJson import JsonValue, parse_json_value
from ParserRuntime.Scan import ParserCapture
from ParserRuntime.Transform import (
  FieldType,
  FieldValue,
  FieldResult,
  ParserContext,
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

fn expect_timestamp(result :: FieldResult, wanted :: Int) do
  case result do
    Parsed(TimestampValue(actual)) -> assert_eq(actual, wanted)
    _ -> panic("expected parsed timestamp")
  end
end

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

fn wrapped_json_scalar_hashes() -> Unit!String do
  let context = ParserContext {
    syslog_year: 1970,
    hash_keys: Some((Bytes.from_utf8("bind-fixture-edge"), Bytes.from_utf8("bind-fixture-server")))
  }
  for (raw, digest) in [
      ("1", "f7ea7c967ce2e861"),
      ("1.00", "f7ea7c967ce2e861"),
      ("1.0000000000000001", "f7ea7c967ce2e861"),
      ("-0.0", "1684ea10a1f2a869"),
      ("4.2e1", "a5d24a0e993073e0"),
      ("1e-6", "80f5b11b42440f87"),
      ("1e-7", "ffd85d29743b03a5"),
      ("1e20", "a5b30c91b7b78a45"),
      ("1e21", "e6e2022375f6c7ca"),
      ("-1.25e20", "76bfcdf9c1e6108e"),
      ("9007199254740993", "4ab4997c19e3ef18"),
      ("true", "3378794552861859"),
      ("false", "9b7b800ee854c22a")
    ] do
    let value = parse_json_value(raw)?
    for capture in [CapturedValue(value), CapturedText(raw), CapturedValue(JsonString(raw))] do
      let token = "<user:" <> digest <> ">"
      expect_string(parse_field(capture, StringType, [Cast(JsonType), Hash("user")], context), token)
      expect_string(parse_field(capture, StringType,
        [Cast(JsonType), Cast(JsonType), Hash("user"), Hash("other")], context), token)
      case parse_field(capture, IntType, [Cast(JsonType), Hash("user")], context) do
        Redacted(actual) -> assert_eq(actual, token)
        _ -> panic("expected non-string hash redaction")
      end
    end
  end
  for raw in ["1e9999", "null", "\"1\"", "\"true\"", "[1]", "{\"n\":1}"] do
    expect_failure(parse_field(CapturedText(raw), StringType, [Cast(JsonType), Hash("user")], context),
      "type_mismatch")
  end
  expect_failure(parse_json_text("true", StringType, [Hash("user")]), "type_mismatch")
  Ok(())
end

test("JSON hash accepts only finite numeric and boolean scalar values and preserves tag identity") do
  verify(wrapped_json_scalar_hashes())
end

test("implicit JSON timestamps preserve exact integral milliseconds and integer errors") do
  for (raw, wanted) in [("1", 1), ("-1.00", -1), ("4.2e1", 42), ("-0.0", 0)] do
    expect_timestamp(parse_json_text(raw, TimestampType, []), wanted)
    expect_timestamp(parse_json_text(raw, TimestampType, [Cast(JsonType)]), wanted)
    expect_timestamp(parse_json_text(raw, TimestampType, [Cast(IntType)]), wanted)
  end
  expect_timestamp(parse_field(CapturedValue(JsonNumber("1")), TimestampType,
    [Cast(JsonType)], default_context()), 1)
  for raw in ["1.25", "1.0000000000000001", "true", "false", "null", "\"1\"",
      "\"2026-12-02T00:00:00Z\"", "[1]", "{\"n\":1}"] do
    expect_failure(parse_json_text(raw, TimestampType, []), "type_mismatch")
  end
  expect_failure(parse_json_text("9223372036854775808", TimestampType, []), "int_overflow")
  expect_failure(parse_json_text("9223372036854775808", TimestampType, [ParseTime("unix_ms")]), "invalid_time")
  expect_failure(parse_json_text("1.0000000000000001", TimestampType, [ParseTime("unix_ms")]), "invalid_time")
  case parse_field(CapturedValue(JsonNull), TimestampType, [Cast(JsonType)], default_context()) do
    Missing -> ()
    _ -> panic("direct structured null must stay missing")
  end
end

fn incumbent_shortest_float_text() -> Unit!String do
  let context = ParserContext {
    syslog_year: 1970,
    hash_keys: Some((Bytes.from_utf8("bind-fixture-edge"), Bytes.from_utf8("bind-fixture-server")))
  }
  for (raw, text, digest) in [
      ("1000000000000000.25", "1000000000000000.3", "59ed39ee1cb0b538"),
      ("-1000000000000000.25", "-1000000000000000.3", "d274cb9846933964"),
      ("1000000000000000.75", "1000000000000000.8", "ff0fe409c434702c"),
      ("1000000000000000.125", "1000000000000000.1", "1045388f5f07a39f"),
      ("1000000000000000.375", "1000000000000000.4", "165a81b10e756452"),
      ("100000000000000.125", "100000000000000.13", "c36b8f4bd7ea46df"),
      ("10000000000000.0625", "10000000000000.063", "37cf4a5e4b38adb7"),
      ("1000000000000.03125", "1000000000000.0313", "220f756ae30e53bf"),
      ("5e-324", "5e-324", "c8546961147a5374"),
      ("1e-323", "1e-323", "2c3645b5ddf53c95"),
      ("1e-325", "0", "1684ea10a1f2a869"),
      ("-1e-325", "0", "1684ea10a1f2a869"),
      ("-0.0", "0", "1684ea10a1f2a869"),
      ("0.99999999999999995", "1", "f7ea7c967ce2e861"),
      ("0.00000099999999999999995", "0.000001", "80f5b11b42440f87"),
      ("999999999999999999999", "1e+21", "e6e2022375f6c7ca"),
      ("9.999999999999997e-7", "9.999999999999997e-7", "699b561146bbc1ee")
    ] do
    let capture = CapturedValue(parse_json_value(raw)?)
    let tag = "<user:" <> digest <> ">"
    expect_string(parse_field(capture, StringType, [Cast(FloatType), Cast(StringType)], context), text)
    expect_string(parse_field(capture, StringType, [Cast(FloatType), Hash("user")], context), tag)
    expect_string(parse_field(capture, StringType, [Hash("user")], context), tag)
    expect_string(parse_field(capture, StringType, [Cast(JsonType), Hash("user")], context), tag)
    expect_string(parse_field(capture, StringType, [Cast(JsonType), Cast(StringType)], context), raw)
  end
  let integer = CapturedValue(JsonNumber("9007199254740993"))
  expect_string(parse_field(integer, StringType, [Cast(IntType), Hash("user")], context),
    "<user:251ee10e0504ccd7>")
  expect_string(parse_field(integer, StringType, [Cast(JsonType), Cast(IntType), Hash("user")], context),
    "<user:251ee10e0504ccd7>")
  Ok(())
end

test("canonical scalar text preserves incumbent shortest tie and HMAC identity") do
  verify(incumbent_shortest_float_text())
end
