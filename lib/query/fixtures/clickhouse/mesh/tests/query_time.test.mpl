from QueryRelation import QueryWindow
from QueryTime import decode_query_time, decode_timestamp_ns, duration_ns, parse_rfc3339_ns

fn expect_ok<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(reason) ->
      panic(reason)
      expect_ok(result)
  end
end

test("RFC 3339 offsets and fractions preserve exact Unix nanoseconds") do
  assert_eq(parse_rfc3339_ns("1970-01-01T05:30:00.000000001+05:30"), Ok(1))
  assert_eq(parse_rfc3339_ns("1969-12-31T23:59:59.999999999Z"), Ok(-1))
  assert_eq(parse_rfc3339_ns("1969-12-31T19:00:00.01-05:00"), Ok(10_000_000))
  assert_eq(parse_rfc3339_ns("1677-09-21T00:12:43.145224192Z"), Ok(-9_223_372_036_854_775_808))
  assert_eq(parse_rfc3339_ns("2262-04-11T23:47:16.854775807Z"), Ok(9_223_372_036_854_775_807))
  for invalid in [
    "1677-09-21T00:12:43.145224191Z",
    "2262-04-11T23:47:16.854775808Z",
    "2026-02-29T00:00:00Z",
    "2026-11-26T00:00:00",
    "2026-11-26 00:00:00Z",
    "2026-11-26T00:00:00.0000000001Z"
  ] do
    assert_eq(Result.is_err(parse_rfc3339_ns(invalid)), true)
  end
end

test("relative ranges use the supplied clock and reject arithmetic overflow") do
  let input = expect_ok(Json.parse("{\"range\":\"7d\",\"interval\":\"1h\",\"compare\":\"previous_period\"}"))
  let time = expect_ok(decode_query_time(input, 604_800_000_000_001))
  assert_eq(time.window, QueryWindow { from_ns: 1, until_ns: 604_800_000_000_001 })
  assert_eq(time.interval_seconds, Some(3600))
  assert_eq(time.compare_previous, true)
  assert_eq(Result.is_err(decode_query_time(input, -9_223_372_036_854_775_808)), true)
  assert_eq(Result.is_err(duration_ns("9223372036854775807w")), true)
  assert_eq(Result.is_err(duration_ns("01d")), true)
end

test("time bounds require one complete representation and canonical decimals") do
  let wire = expect_ok(Json.parse("{\"from_ns\":\"10\",\"until_ns\":\"11\",\"interval\":\"auto\"}"))
  let decoded = expect_ok(decode_query_time(wire, 0))
  assert_eq(decoded.window, QueryWindow { from_ns: 10, until_ns: 11 })
  assert_eq(decoded.interval_seconds, None)
  for invalid in [
    "{\"range\":\"7d\",\"from_ns\":\"10\",\"until_ns\":\"11\"}",
    "{\"from_ns\":\"10\"}",
    "{\"from_ns\":\"20\",\"until_ns\":\"10\"}",
    "{\"from_ns\":10,\"until_ns\":\"11\"}",
    "{\"range\":\"7d\",\"compare\":\"last_year\"}"
  ] do
    assert_eq(Result.is_err(decode_query_time(expect_ok(Json.parse(invalid)), 0)), true)
  end
  assert_eq(Result.is_err(decode_timestamp_ns(expect_ok(Json.parse("\"00\"")))), true)
end
