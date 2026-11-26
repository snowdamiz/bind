from Parser import (
  ParserInput,
  decode_spec,
  run,
  run_record
)
from ParserRuntime.ResultJson import (
  binary64,
  result_json
)
from ParserRuntime.Transform import (
  ParserContext,
  default_context
)
from Record import (
  TemplateCapture,
  decode_segment_record
)
from RecordJson import (
  JsonValue,
  encode_json_value,
  parse_json_value
)

fn check(spec_text :: String, input :: ParserInput, expected :: String) -> Unit!String do
  let spec = decode_spec(spec_text)?
  let output = result_json(run(spec, input, default_context()))
  let encoded = encode_json_value(output)?
  assert_eq(encoded, expected)
  Ok(())
end

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

fn order_spec() -> String do
  """
  {"spec_version":1,"match":{"kind":"text","segments":[{"lit":"order "},{"hole":"order_id"},
    {"lit":" paid "},{"hole":"amount","class":"int"},{"lit":" in "},
    {"hole":"elapsed","class":"int"},{"lit":"ms"}]},"fields":[
    {"name":"order_id","from":{"hole":"order_id"},"type":"string"},
    {"name":"amount_usd","from":{"hole":"amount"},"type":"float","transforms":[{"op":"scale","div":100}]},
    {"name":"duration_ms","from":{"hole":"elapsed"},"type":"int"}]}
  """
end

fn order_result() -> String do
  """{"matched":true,"fields":{"order_id":{"status":"ok","type":"string","value":"ord_8f2a"},"amount_usd":{"status":"ok","type":"float","value":"4033fd70a3d70a3d"},"duration_ms":{"status":"ok","type":"int","value":"212"}}}"""
end

test("section 5 order matcher divides 1999 by 100 once") do
  verify(check(order_spec(), TextInput("order ord_8f2a paid 1999 in 212ms"), order_result()))
  verify(check(order_spec(),
    TextInput("order ord_8f2a paid 1999 in 212ms extra"),
    """{"matched":false}"""))
end

fn record_order() -> Unit!String do
  let wire = """{"project_id":42,"env":"prod","service":"checkout","release":"r1","ts":100,"observed_ts":123,"severity":9,"attrs":{},"body":"order ord_8f2a paid 1999 in 212ms"}"""
  let record = decode_segment_record(wire)?
  let parser = decode_spec(order_spec())?
  let encoded = encode_json_value(result_json(run_record(parser, record, default_context())))?
  assert_eq(encoded, order_result())
  Ok(())
end

test("loader entry point reads the decoded record body") do
  verify(record_order())
end

fn object_message() -> Unit!String do
  let spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["msg","req.method","latency_s"],
      "message":{"path":"msg","segments":[{"lit":"request "},{"hole":"id","class":"uuid"},{"lit":" completed"}]}},
    "fields":[{"name":"request_id","from":{"hole":"id"},"type":"string"},
      {"name":"method","from":{"path":"req.method"},"type":"enum","transforms":[{"op":"lower"},{"op":"enum_map","map":{"post":"POST"}}]},
      {"name":"duration","from":{"path":"latency_s"},"type":"float","transforms":[{"op":"unit","from":"s","to":"ms"}]},
      {"name":"unavailable","from":{"path":"req.extra"},"type":"string"}]}
    """
  let object = parse_json_value("""{"msg":"request 550e8400-e29b-41d4-a716-446655440000 completed","req":{"method":"Post"},"latency_s":0.145}""")?
  check(spec,
    ObjectInput(object),
    """{"matched":true,"fields":{"request_id":{"status":"ok","type":"string","value":"550e8400-e29b-41d4-a716-446655440000"},"method":{"status":"ok","type":"enum","value":"POST"},"duration":{"status":"ok","type":"float","value":"4062200000000000"},"unavailable":{"status":"missing"}}}""")
end

test("object shape, nested paths, and a message hole share a match") do
  verify(object_message())
end

test("SDK arguments require exact literals and arity and retain JSON numbers") do
  let spec = """
    {"spec_version":1,"match":{"kind":"args","strings":[""," paid "," in ","ms"]},"fields":[
      {"name":"order_id","from":{"arg":0},"type":"string"},
      {"name":"amount_usd","from":{"arg":1},"type":"float","transforms":[{"op":"scale","div":100}]},
      {"name":"duration_ms","from":{"arg":2},"type":"int"}]}
    """
  let arguments = [JsonString("ord_8f2a"), JsonNumber("1999"), JsonNumber("212")]
  let tpl = TemplateCapture { strings: ["", " paid ", " in ", "ms"], args: arguments }
  verify(check(spec, ArgsInput(tpl), order_result()))
  let wrong = TemplateCapture { strings: ["", " PAID ", " in ", "ms"], args: arguments }
  verify(check(spec, ArgsInput(wrong), """{"matched":false}"""))
end

test("adjacent fixed and self-delimiting holes decode without backtracking") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"id","class":"uuid"},{"hole":"quoted","class":"quoted"},
      {"hole":"json","class":"json"},{"hole":"tail","class":"rest"}]},"fields":[
      {"name":"q","from":{"hole":"quoted"},"type":"string"},{"name":"payload","from":{"hole":"json"},"type":"json"},
      {"name":"tail","from":{"hole":"tail"},"type":"string"}]}
    """
  verify(check(spec,
    TextInput("550e8400-e29b-41d4-a716-446655440000'雪\\'s'{\"bracket\":\"]\",\"pair\":[1]}e\u{0301}🙂"),
    """{"matched":true,"fields":{"q":{"status":"ok","type":"string","value":"雪's"},"payload":{"status":"ok","type":"json","value":{"bracket":"]","pair":[1]}},"tail":{"status":"ok","type":"string","value":"e\u{0301}🙂"}}}"""))
  verify(check(spec,
    TextInput("550e8400-e29b-41d4-a716-446655440000'hello'{]"),
    """{"matched":false}"""))
end

test("lexical success keeps overflow and redaction separate from no-match") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"int","class":"int"},{"lit":" "},
      {"hole":"any","class":"uuid"},{"lit":" "},{"hole":"mask","class":"hex"}]},"fields":[
      {"name":"number","from":{"hole":"int"},"type":"int"},{"name":"tag","from":{"hole":"any"},"type":"string"},
      {"name":"tag_number","from":{"hole":"any"},"type":"int"},{"name":"secret","from":{"hole":"mask"},"type":"string"}]}
    """
  verify(check(spec,
    TextInput("9223372036854775808 <email:9f2c41d07a3b55e1> <secret:jwt>"),
    """{"matched":true,"fields":{"number":{"status":"parse_error","code":"int_overflow"},"tag":{"status":"ok","type":"string","value":"<email:9f2c41d07a3b55e1>"},"tag_number":{"status":"redacted","token":"<email:9f2c41d07a3b55e1>"},"secret":{"status":"redacted","token":"<secret:jwt>"}}}"""))
  verify(check(spec, TextInput("NaN <card> <secret:jwt>"), """{"matched":false}"""))
end

test("until selects the first literal and counts the UTF-8 byte limit") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"first","class":"until"},{"lit":"☃"},
      {"hole":"tail","class":"rest"}]},"fields":[{"name":"first","from":{"hole":"first"},"type":"string"},
      {"name":"tail","from":{"hole":"tail"},"type":"string"}]}
    """
  verify(check(spec,
    TextInput("e\u{0301}☃one☃two"),
    """{"matched":true,"fields":{"first":{"status":"ok","type":"string","value":"e\u{0301}"},"tail":{"status":"ok","type":"string","value":"one☃two"}}}"""))
  let bound = """{"spec_version":1,"match":{"kind":"text","segments":[{"hole":"text","class":"word"}]},"fields":[]}"""
  let at_limit = String.repeat("🙂", 16384)
  verify(check(bound, TextInput(at_limit), """{"matched":true,"fields":{}}"""))
  verify(check(bound, TextInput(at_limit <> "a"), """{"matched":false}"""))
end

test("float result encoding preserves signed zero and the smallest subnormal") do
  assert_eq(binary64(0.0), "0000000000000000")
  case String.to_float("-0") do
    Some(n) -> assert_eq(binary64(n), "8000000000000000")
    None -> panic("could not parse signed zero")
  end
  case String.to_float("5e-324") do
    Some(n) -> assert_eq(binary64(n), "0000000000000001")
    None -> panic("could not parse subnormal")
  end
end

test("time holes handle ISO 8601, syslog, and Apache offsets") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"stamp","class":"time"}]},"fields":[
    {"name":"at","from":{"hole":"stamp"},"type":"timestamp"}]}
    """
  verify(check(spec,
    TextInput("2026-11-26T15:00:00+01:00"),
    """{"matched":true,"fields":{"at":{"status":"ok","type":"timestamp","value":1795701600000}}}"""))
  verify(check(spec,
    TextInput("Jan  2 03:04:05"),
    """{"matched":true,"fields":{"at":{"status":"ok","type":"timestamp","value":97445000}}}"""))
  verify(check(spec,
    TextInput("[10/Oct/2000:13:55:36 -0700]"),
    """{"matched":true,"fields":{"at":{"status":"ok","type":"timestamp","value":971211336000}}}"""))
  verify(check(spec, TextInput("2026-02-29T00:00:00Z"), """{"matched":false}"""))
end

test("IP prefixes, mask tokens, and dropped fields remain distinct") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"address","class":"ip"},{"lit":" "},
      {"hole":"trace","class":"hex"},{"lit":" "},{"hole":"note","class":"rest"}]},"fields":[
    {"name":"ip","from":{"hole":"address"},"type":"string","transforms":[{"op":"mask","mode":"ip_prefix"}]},
    {"name":"trace","from":{"hole":"trace"},"type":"string","transforms":[{"op":"mask","kind":"secret"}]},
    {"name":"note","from":{"hole":"note"},"type":"string","transforms":[{"op":"drop"}]}]}
    """
  let tail = ""","trace":{"status":"redacted","token":"<secret>"},"note":{"status":"dropped"}}}"""
  let ipv4 = """{"matched":true,"fields":{"ip":{"status":"ok","type":"string","value":"203.0.113.0/24"}"""
  let ipv6 = """{"matched":true,"fields":{"ip":{"status":"ok","type":"string","value":"2001:db8:abcd::/48"}"""
  verify(check(spec, TextInput("203.0.113.42 0xDEADBEEF discard this"), ipv4 <> tail))
  verify(check(spec, TextInput("2001:DB8:ABCD:AA::44 deadbeef discard this"), ipv6 <> tail))
  verify(check(spec, TextInput("203.0.113.300 0xDEADBEEF discard this"), """{"matched":false}"""))
end

test("single-quoted escapes at the 64 KiB boundary decode completely") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"q","class":"quoted"}]},
    "fields":[{"name":"value","from":{"hole":"q"},"type":"string"}]}
    """
  let input = "'" <> String.repeat("\\'", 32767) <> "'"
  let expected = """{"matched":true,"fields":{"value":{"status":"ok","type":"string","value":""""
    <> String.repeat("'", 32767)
    <> "\"}}}"
  verify(check(spec, TextInput(input), expected))
end

fn keyed_transform() -> Unit!String do
  let spec = decode_spec("""
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"email"}]},"fields":[
      {"name":"email","type":"string","from":{"hole":"email"},
       "transforms":[{"op":"lower"},{"op":"hash","kind":"email"}]}]}
    """)?
  let context = ParserContext {
    syslog_year: 1970,
    hash_keys: Some((Bytes.from_utf8("bind-fixture-edge"), Bytes.from_utf8("bind-fixture-server")))
  }
  let input = TextInput("ALICE@EXAMPLE.COM")
  let keyed = encode_json_value(result_json(run(spec, input, context)))?
  assert_eq(keyed,
    """{"matched":true,"fields":{"email":{"status":"ok","type":"string","value":"<email:9fc5da563570de50>"}}}""")
  let missing_key = encode_json_value(result_json(run(spec, input, default_context())))?
  assert_eq(missing_key,
    """{"matched":true,"fields":{"email":{"status":"parse_error","code":"type_mismatch"}}}""")
  Ok(())
end

test("hash applies both project HMAC stages and requires keys") do
  verify(keyed_transform())
end

fn exact_int_payload() -> Unit!String do
  let spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["integral","fraction"]},"fields":[
    {"name":"integral","from":{"path":"integral"},"type":"int"},
    {"name":"fraction","from":{"path":"fraction"},"type":"int"}]}
    """
  let input = parse_json_value("""{"integral":9.223372036854775807e18,"fraction":9007199254740993.01}""")?
  check(spec,
    ObjectInput(input),
    """{"matched":true,"fields":{"integral":{"status":"ok","type":"int","value":"9223372036854775807"},"fraction":{"status":"parse_error","code":"type_mismatch"}}}""")
end

test("integral JSON exponent notation retains int64 precision") do
  verify(exact_int_payload())
end

fn structured_types() -> Unit!String do
  let spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["price","optional"]},"fields":[
      {"name":"strict","from":{"path":"price"},"type":"int"},
      {"name":"cast","from":{"path":"price"},"type":"int","transforms":[{"op":"cast","to":"int"}]},
      {"name":"absent","from":{"path":"optional"},"type":"string","transforms":[{"op":"drop"}]}]}
    """
  let payload = parse_json_value("""{"price":"29","optional":null}""")?
  check(spec,
    ObjectInput(payload),
    """{"matched":true,"fields":{"strict":{"status":"parse_error","code":"type_mismatch"},"cast":{"status":"ok","type":"int","value":"29"},"absent":{"status":"missing"}}}""")
end

test("structured nulls stay missing and numeric strings require a transform") do
  verify(structured_types())
end

test("JSON holes retain the original text for string fields") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"payload","class":"json"}]},"fields":[
      {"name":"source","from":{"hole":"payload"},"type":"string"},
      {"name":"object","from":{"hole":"payload"},"type":"json"}]}
    """
  verify(check(spec,
    TextInput("""{"a": 1, "b": 2}"""),
    """{"matched":true,"fields":{"source":{"status":"ok","type":"string","value":"{\\"a\\": 1, \\"b\\": 2}"},"object":{"status":"ok","type":"json","value":{"a":1,"b":2}}}}"""))
end
