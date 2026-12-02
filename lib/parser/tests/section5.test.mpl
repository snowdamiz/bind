from Parser import (
  ParserInput,
  decode_spec,
  run,
  run_record
)
from ParserRuntime.Cursor import (
  number_end,
  scan_input
)
from ParserRuntime.ResultJson import (
  binary64,
  result_json
)
from ParserRuntime.Transform import (
  ParserContext,
  default_context
)
from ParserRuntime.Value import seconds_milliseconds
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

test("wide object lookup keeps the last member when keys repeat") do
  let spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["first","last"]},"fields":[
      {"name":"first","from":{"path":"first"},"type":"int"},
      {"name":"last","from":{"path":"last"},"type":"int"},
      {"name":"absent","from":{"path":"absent"},"type":"int"}]}
    """
  let middle = for i in 0..4000 do
    ("k#{i}", JsonNumber("0"))
  end
  let object = JsonObject([("first", JsonNumber("1")), ("last", JsonNumber("2"))]
    ++ middle
    ++ [("last", JsonNumber("3"))])
  verify(check(spec,
    ObjectInput(object),
    """{"matched":true,"fields":{"first":{"status":"ok","type":"int","value":"1"},"last":{"status":"ok","type":"int","value":"3"},"absent":{"status":"missing"}}}"""))
end

test("unit conversion multiplies then divides by the reduced integer ratio") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"n","class":"int"}]},"fields":[
      {"name":"seconds","from":{"hole":"n"},"type":"float","transforms":[{"op":"unit","from":"ms","to":"s"}]},
      {"name":"kilobytes","from":{"hole":"n"},"type":"float","transforms":[{"op":"unit","from":"KiB","to":"KB"}]}]}
    """
  verify(check(spec,
    TextInput("9"),
    """{"matched":true,"fields":{"seconds":{"status":"ok","type":"float","value":"3f826e978d4fdf3b"},"kilobytes":{"status":"ok","type":"float","value":"40226e978d4fdf3b"}}}"""))
end

test("unit accepts strict structured numeric strings without implicit widening") do
  let expected = """{"matched":true,"fields":{"identity":{"status":"ok","type":"float","value":"c049000000000000"},"multiplied":{"status":"ok","type":"float","value":"c0e86a0000000000"},"divided":{"status":"ok","type":"float","value":"bfa999999999999a"},"cross_base":{"status":"ok","type":"float","value":"c04999999999999a"},"integer":{"status":"ok","type":"int","value":"-50000"},"implicit_float":{"status":"parse_error","code":"type_mismatch"},"implicit_int":{"status":"parse_error","code":"type_mismatch"}}}"""
  let mismatch = """{"status":"parse_error","code":"type_mismatch"}"""
  let errors = """{"matched":true,"fields":{"identity":#{mismatch},"multiplied":#{mismatch},"divided":#{mismatch},"cross_base":#{mismatch},"integer":#{mismatch},"implicit_float":#{mismatch},"implicit_int":#{mismatch}}}"""
  for (match_json, from_json, args) in [
    ("""{"kind":"object","shape":["v"]}""", """{"path":"v"}""", false),
    ("""{"kind":"args","strings":["",""]}""", """{"arg":0}""", true)
  ] do
    let spec = """
      {"spec_version":1,"match":#{match_json},"fields":[
        {"name":"identity","from":#{from_json},"type":"float","transforms":[{"op":"unit","from":"ms","to":"ms"}]},
        {"name":"multiplied","from":#{from_json},"type":"float","transforms":[{"op":"unit","from":"s","to":"ms"}]},
        {"name":"divided","from":#{from_json},"type":"float","transforms":[{"op":"unit","from":"ms","to":"s"}]},
        {"name":"cross_base","from":#{from_json},"type":"float","transforms":[{"op":"unit","from":"KiB","to":"KB"}]},
        {"name":"integer","from":#{from_json},"type":"int","transforms":[{"op":"unit","from":"s","to":"ms"}]},
        {"name":"implicit_float","from":#{from_json},"type":"float"},
        {"name":"implicit_int","from":#{from_json},"type":"int"}]}
      """
    for raw in [JsonString("-.5E+2"), JsonString("."), JsonString("19."),
      JsonString(".5e+"), JsonString(" .5"), JsonString("0x10"), JsonString(""), JsonBool(true)] do
      let input = if args do
        ArgsInput(TemplateCapture { strings: ["", ""], args: [raw] })
      else
        ObjectInput(JsonObject([("v", raw)]))
      end
      let wanted = case raw do
        JsonString("-.5E+2") -> expected
        _ -> errors
      end
      verify(check(spec, input, wanted))
    end
  end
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

fn expected_text(value :: String) -> String do
  """{"matched":true,"fields":{"value":{"status":"ok","type":"string","value":"""
    <> Json.encode_string(value)
    <> "}}}"
end

test("casting a scaled integer hole to string uses the canonical decimal spelling") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"int"}]},"fields":[
      {"name":"value","from":{"hole":"v"},"type":"string","transforms":[
        {"op":"scale","div":2},{"op":"cast","to":"string"}]}]}
    """
  verify(check(spec, TextInput("9223372036854775808"), expected_text("4611686018427388000")))
  verify(check(spec, TextInput("+00043"), expected_text("21.5")))
end

fn simple_text_spec(class :: String) -> String do
  """{"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"""
    <> Json.encode_string(class)
    <> """}]},"fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}"""
end

test("only a complete recognized captured value is a redaction token") do
  let until_spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"m","class":"until"},{"lit":";"}]},
      "fields":[{"name":"value","from":{"hole":"m"},"type":"string"}]}
    """
  let tag = "<email:9f2c41d07a3b55e1>"
  verify(check(until_spec, TextInput(tag <> " bounced;"), expected_text(tag <> " bounced")))
  verify(check(until_spec,
    TextInput("<card>;"),
    """{"matched":true,"fields":{"value":{"status":"redacted","token":"<card>"}}}"""))
  let word = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"w"},{"lit":" ok"}]},
      "fields":[{"name":"value","from":{"hole":"w"},"type":"string"}]}
    """
  verify(check(word, TextInput("<div>hello ok"), expected_text("<div>hello")))
  verify(check(word, TextInput("<card>hello ok"), expected_text("<card>hello")))
  verify(check(simple_text_spec("word"), TextInput("<nil>"), expected_text("<nil>")))
  verify(check(simple_text_spec("int"), TextInput("<nil>"), """{"matched":false}"""))
  verify(check(simple_text_spec("int"),
    TextInput("<email:9F2C41D07A3B55E1>"),
    """{"matched":true,"fields":{"value":{"status":"redacted","token":"<email:9F2C41D07A3B55E1>"}}}"""))
  let inner = "<email:~" <> String.repeat("a", 64) <> ">"
  let hidden = """{"matched":true,"fields":{"value":{"status":"redacted","token":"<redacted>"}}}"""
  verify(check(simple_text_spec("word"), TextInput(inner), hidden))
  verify(check(simple_text_spec("quoted"), TextInput("\"" <> inner <> "\""), hidden))
  verify(check(simple_text_spec("quoted"), TextInput("\"" <> tag <> "\""), expected_text(tag)))
end

test("custom inner-edge spans mask both sides of a literal boundary") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"lit":"☃<"},
      {"hole":"label","class":"until"},{"lit":":"},{"hole":"digest","class":"until"},
      {"lit":"> "},{"hole":"status","class":"int"}]},
      "fields":[{"name":"label","from":{"hole":"label"},"type":"string","transforms":[{"op":"drop"}]},
      {"name":"digest","from":{"hole":"digest"},"type":"string"},
      {"name":"status","from":{"hole":"status"},"type":"int"}]}
    """
  let digest = String.repeat("ab", 32)
  verify(check(spec,
    TextInput("☃<user_scope0:~" <> digest <> "> 204"),
    """{"matched":true,"fields":{"label":{"status":"redacted","token":"<redacted>"},"digest":{"status":"redacted","token":"<redacted>"},"status":{"status":"ok","type":"int","value":"204"}}}"""))
  verify(check(spec,
    TextInput("☃<user_scope0:9f2c41d07a3b55e1> 204"),
    """{"matched":true,"fields":{"label":{"status":"dropped"},"digest":{"status":"ok","type":"string","value":"9f2c41d07a3b55e1"},"status":{"status":"ok","type":"int","value":"204"}}}"""))
  verify(check(simple_text_spec("int"),
    TextInput("<user:~" <> digest <> ">"),
    """{"matched":true,"fields":{"value":{"status":"redacted","token":"<redacted>"}}}"""))
  for value in ["<user>", "<user:9f2c41d07a3b55e1>", "<user:~" <> digest <> "a>"] do
    verify(check(simple_text_spec("word"), TextInput(value), expected_text(value)))
    verify(check(simple_text_spec("int"), TextInput(value), """{"matched":false}"""))
  end
end

test("empty holes and holes that touch a token boundary keep their values") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[
      {"hole":"left","class":"until"},{"lit":"<user:"},
      {"hole":"empty","class":"until"},{"lit":"~"},
      {"hole":"digest","class":"until"},{"lit":">"},{"hole":"right","class":"rest"}]},
      "fields":[{"name":"left","from":{"hole":"left"},"type":"string"},
      {"name":"empty","from":{"hole":"empty"},"type":"string"},
      {"name":"digest","from":{"hole":"digest"},"type":"string"},
      {"name":"right","from":{"hole":"right"},"type":"string"}]}
    """
  verify(check(spec,
    TextInput("left<user:~" <> String.repeat("a", 64) <> ">right"),
    """{"matched":true,"fields":{"left":{"status":"ok","type":"string","value":"left"},"empty":{"status":"ok","type":"string","value":""},"digest":{"status":"redacted","token":"<redacted>"},"right":{"status":"ok","type":"string","value":"right"}}}"""))
end

test("a following colon takes a whole custom word token only at its end") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"label","class":"word"},
      {"lit":":"},{"hole":"rest","class":"rest"}]},
      "fields":[{"name":"label","from":{"hole":"label"},"type":"string"},
      {"name":"rest","from":{"hole":"rest"},"type":"string"}]}
    """
  let tag = "<user:~" <> String.repeat("a", 64) <> ">"
  verify(check(spec,
    TextInput(tag),
    """{"matched":true,"fields":{"label":{"status":"redacted","token":"<redacted>"},"rest":{"status":"redacted","token":"<redacted>"}}}"""))
  verify(check(spec,
    TextInput(tag <> ":ok"),
    """{"matched":true,"fields":{"label":{"status":"redacted","token":"<redacted>"},"rest":{"status":"ok","type":"string","value":"ok"}}}"""))
end

test("decoded inner-edge tags mask quoted text and whole JSON captures") do
  let escaped = "\\u003cuser\\u003a\\u007e" <> String.repeat("\\u0061", 64) <> "\\u003e"
  let hidden = """{"matched":true,"fields":{"value":{"status":"redacted","token":"<redacted>"}}}"""
  for quote in ["'", "\""] do
    verify(check(simple_text_spec("quoted"),
      TextInput(quote <> "before" <> escaped <> "after" <> quote),
      hidden))
  end
  let payload = "{\"outer\":[{\"" <> escaped <> "\":true}]}"
  verify(check(simple_text_spec("json"), TextInput(payload), hidden))
  let cast_spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"rest"}]},
      "fields":[{"name":"value","from":{"hole":"v"},"type":"json","transforms":[{"op":"cast","to":"json"},{"op":"drop"}]}]}
    """
  verify(check(cast_spec, TextInput(payload), hidden))
  let duplicate = "{\"a\":\"" <> escaped <> "\",\"a\":\"safe\"}"
  verify(check(simple_text_spec("json"), TextInput(duplicate), hidden))
  verify(check(cast_spec, TextInput(duplicate), hidden))
  let literal = String.replace(escaped, "\\", "\\\\")
  let clean = "{\"a\":\"" <> literal <> "\",\"a\":\"safe\"}"
  verify(check(simple_text_spec("json"), TextInput(clean), expected_text(clean)))
  verify(check(cast_spec,
    TextInput(clean),
    """{"matched":true,"fields":{"value":{"status":"dropped"}}}"""))
end

test("structured subtrees and object message holes mask inner-edge tags") do
  let tag = "<user:~" <> String.repeat("e", 64) <> ">"
  let object_spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["extras","msg"],
      "message":{"path":"msg","segments":[{"lit":"<"},{"hole":"v","class":"until"},{"lit":">"}]}},
      "fields":[{"name":"v","from":{"hole":"v"},"type":"string"},
      {"name":"data","from":{"path":"extras"},"type":"json"},
      {"name":"safe","from":{"path":"extras.keep"},"type":"string"}]}
    """
  let nested = JsonObject([
    ("keep", JsonString("safe")),
    ("mask", JsonArray([JsonString("prefix " <> tag)]))
  ])
  let body = JsonObject([("extras", nested), ("msg", JsonString(tag))])
  verify(check(object_spec,
    ObjectInput(body),
    """{"matched":true,"fields":{"v":{"status":"redacted","token":"<redacted>"},"data":{"status":"redacted","token":"<redacted>"},"safe":{"status":"ok","type":"string","value":"safe"}}}"""))
  let args_spec = """
    {"spec_version":1,"match":{"kind":"args","strings":["",""]},
      "fields":[{"name":"value","from":{"arg":0},"type":"json"}]}
    """
  let tpl = TemplateCapture { strings: ["", ""], args: [nested] }
  verify(check(args_spec,
    ArgsInput(tpl),
    """{"matched":true,"fields":{"value":{"status":"redacted","token":"<redacted>"}}}"""))
end

test("fixed syntax consumes delimiters inside UUIDs and timestamps") do
  let cases = [
    ("uuid", "-", "550e8400-e29b-41d4-a716-446655440000"),
    ("time", "Z", "2026-11-26T15:00:00Z")
  ]
  for (class, delimiter, value) in cases do
    let spec = """
      {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"#{class}"},{"lit":"#{delimiter}"}]},
        "fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}
      """
    verify(check(spec, TextInput(value <> delimiter), expected_text(value)))
  end
end

test("scalar captures stop at the first literal within the line") do
  let cases = [
    ("word", "-", "word", "word-with-hyphens"),
    ("ip", ".1", "10.0.0.2", "10.1.0.2"),
    ("ip", ":8080", "2001:db8::1", "2001:8080::1"),
    ("float", ".0", "1.25", "1.0"),
    ("float", "e1", "1.5", "1e11"),
    ("hex", "f", "deadbee", "deafbe")
  ]
  for (class, delimiter, value, overlap) in cases do
    let spec = """
      {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"#{class}"},{"lit":"#{delimiter}"}]},
        "fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}
      """
    verify(check(spec, TextInput(value <> delimiter), expected_text(value)))
    verify(check(spec, TextInput(overlap <> delimiter), """{"matched":false}"""))
  end
end

test("interior literals select the first complete capture and adjacent holes use the lexer") do
  let word = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v"},{"lit":",id="},{"hole":"tail","class":"rest"}]},
      "fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}
    """
  verify(check(word, TextInput("first,id=second,id=third"), expected_text("first")))
  let ip = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"ip"},{"lit":".message"},{"hole":"tail","class":"rest"}]},
      "fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}
    """
  verify(check(ip, TextInput("10.0.0.1.message tail"), expected_text("10.0.0.1")))
  let adjacent = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"int"},{"hole":"word"}]},
      "fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}
    """
  verify(check(adjacent, TextInput("42ready"), expected_text("42")))
  verify(check(adjacent, TextInput("42"), """{"matched":false}"""))
end

test("number cursor consumes a point only with a following digit inside the limit") do
  let cases = [
    ("19.", 0, 3, true, 2),
    ("19.e2", 0, 5, true, 2),
    ("19.0", 0, 3, true, 2),
    ("19.0", 0, 4, true, 4),
    ("☃+1.0", 3, 6, true, 5),
    (".5", 0, 1, true, 0),
    ("+.", 0, 2, true, 0),
    ("x+.5E+1!", 1, 8, true, 7),
    ("1e+", 0, 3, true, 1),
    ("1.2", 0, 3, false, 1)
  ]
  for (line, at, limit, decimal, expected) in cases do
    assert_eq(number_end(scan_input(line), at, limit, decimal), expected)
  end
end

test("terminal and literal-bounded floats reject dangling decimal points") do
  let terminal = simple_text_spec("float")
  let bounded = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"float"},{"lit":";"}]},
      "fields":[{"name":"value","from":{"hole":"v"},"type":"string"}]}
    """
  let no_match = """{"matched":false}"""
  for line in ["19.", "-19.", "19.e2", ".", "+.", "19.99.", "1e+"] do
    verify(check(terminal, TextInput(line), no_match))
    verify(check(bounded, TextInput(line <> ";"), no_match))
  end
  for line in ["19", "+19.0", ".5", "-.5E+1", "1e-2", "19.99"] do
    verify(check(terminal, TextInput(line), expected_text(line)))
    verify(check(bounded, TextInput(line <> ";"), expected_text(line)))
  end
end

test("historical seed bind-t216-v3 case 88 preserves the first literal boundary") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"h0","class":"float"},{"lit":"0"},
      {"hole":"h1","class":"float"}]},"fields":[
      {"name":"f_h0","from":{"hole":"h0"},"type":"float"},
      {"name":"f_h1","from":{"hole":"h1"},"type":"float"}]}
    """
  verify(check(spec, TextInput("19.99019."), """{"matched":false}"""))
  # The first literal's digit cannot complete the preceding float's fraction.
  # A later "0" would make both captures valid, but must not be tried.
  verify(check(spec, TextInput("19.019019.99"), """{"matched":false}"""))
  verify(check(spec, TextInput("19.99019.99"),
    """{"matched":true,"fields":{"f_h0":{"status":"ok","type":"float","value":"4033fd70a3d70a3d"},"f_h1":{"status":"ok","type":"float","value":"4033fd70a3d70a3d"}}}"""))
end

test("adjacent float and word holes leave an unconsumed point or incomplete exponent") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"float"},{"hole":"tail"}]},
      "fields":[{"name":"value","from":{"hole":"v"},"type":"string"},
      {"name":"tail","from":{"hole":"tail"},"type":"string"}]}
    """
  for (line, value, tail) in [
    ("19.", "19", "."),
    ("19.e2", "19", ".e2"),
    ("1e+", "1", "e+"),
    ("-.5E+1ms", "-.5E+1", "ms")
  ] do
    let expected = """{"matched":true,"fields":{"value":{"status":"ok","type":"string","value":"""
      <> Json.encode_string(value)
      <> """},"tail":{"status":"ok","type":"string","value":"""
      <> Json.encode_string(tail)
      <> "}}}"
    verify(check(spec, TextInput(line), expected))
  end
  verify(check(spec, TextInput("19.99"), """{"matched":false}"""))
end

test("float conversions reject dangling decimal points without losing the text capture") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"rest"}]},"fields":[
      {"name":"raw","from":{"hole":"v"},"type":"string"},
      {"name":"direct","from":{"hole":"v"},"type":"float"},
      {"name":"cast","from":{"hole":"v"},"type":"float","transforms":[{"op":"cast","to":"float"}]},
      {"name":"scaled","from":{"hole":"v"},"type":"float","transforms":[{"op":"scale","div":2}]}]}
    """
  for line in ["19.", "19.e2"] do
    let expected = """{"matched":true,"fields":{"raw":{"status":"ok","type":"string","value":"""
      <> Json.encode_string(line)
      <> """},"direct":{"status":"parse_error","code":"cast_failed"},"cast":{"status":"parse_error","code":"cast_failed"},"scaled":{"status":"parse_error","code":"type_mismatch"}}}"""
    verify(check(spec, TextInput(line), expected))
  end
  verify(check(spec, TextInput(".5E+1"),
    """{"matched":true,"fields":{"raw":{"status":"ok","type":"string","value":".5E+1"},"direct":{"status":"ok","type":"float","value":"4014000000000000"},"cast":{"status":"ok","type":"float","value":"4014000000000000"},"scaled":{"status":"ok","type":"float","value":"4004000000000000"}}}"""))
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
    TextInput("2026-11-26T15:00:00+0100"),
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

test("both quote styles decode dense escapes at the 64 KiB boundary") do
  let spec = simple_text_spec("quoted")
  let body = String.repeat("\\'", 32767)
  let expected = expected_text(String.repeat("'", 32767))
  verify(check(spec, TextInput("'" <> body <> "'"), expected))
  verify(check(spec, TextInput("\"" <> body <> "\""), expected))
  verify(check(spec,
    TextInput("'\\\\\"snow 雪\\\"\\t\\u0021'"),
    expected_text("\\\"snow 雪\"\t!")))
  verify(check(spec, TextInput("'bad\\q'"), """{"matched":false}"""))
  verify(check(spec, TextInput("'bad\0'"), """{"matched":false}"""))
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

fn structured_scalar_hashes() -> Unit!String do
  let spec = decode_spec("""
    {"spec_version":1,"match":{"kind":"args","strings":["",""]},"fields":[
      {"name":"value","from":{"arg":0},"type":"string","transforms":[{"op":"hash","kind":"user"}]}]}
    """)?
  let context = ParserContext {
    syslog_year: 1970,
    hash_keys: Some((Bytes.from_utf8("bind-fixture-edge"), Bytes.from_utf8("bind-fixture-server")))
  }
  let examples = [
    ("4.2e1", "a5d24a0e993073e0"),
    ("1e-6", "80f5b11b42440f87"),
    ("1e-7", "ffd85d29743b03a5"),
    ("1e20", "a5b30c91b7b78a45"),
    ("1e21", "e6e2022375f6c7ca"),
    ("-0.0", "1684ea10a1f2a869"),
    ("true", "3378794552861859"),
    ("-1.25e20", "76bfcdf9c1e6108e")
  ]
  for (lexeme, digest) in examples do
    let value = parse_json_value(lexeme)?
    let tpl = TemplateCapture { strings: ["", ""], args: [value] }
    let output = encode_json_value(result_json(run(spec, ArgsInput(tpl), context)))?
    assert_eq(output, expected_text("<user:" <> digest <> ">"))
  end
  for lexeme in ["1e9999", "[]", "{}"] do
    let value = parse_json_value(lexeme)?
    let tpl = TemplateCapture { strings: ["", ""], args: [value] }
    let output = encode_json_value(result_json(run(spec, ArgsInput(tpl), context)))?
    assert_eq(output,
      """{"matched":true,"fields":{"value":{"status":"parse_error","code":"type_mismatch"}}}""")
  end
  Ok(())
end

test("hash uses canonical text for finite structured scalars") do
  verify(structured_scalar_hashes())
end

fn restrictive_transforms() -> Unit!String do
  let spec = decode_spec("""
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v"}]},"fields":[
      {"name":"keep","from":{"hole":"v"},"type":"string","transforms":[{"op":"hash","kind":"user"},{"op":"hash","kind":"phone"}]},
      {"name":"drop","from":{"hole":"v"},"type":"string","transforms":[{"op":"hash","kind":"email"},{"op":"drop"}]},
      {"name":"mask","from":{"hole":"v"},"type":"int","transforms":[{"op":"hash","kind":"email"},{"op":"mask","kind":"secret"}]},
      {"name":"mapped","from":{"hole":"v"},"type":"enum","transforms":[{"op":"hash","kind":"email"},
       {"op":"enum_map","map":{"<email:9fc5da563570de50>":"fixture"}}]}]}
    """)?
  let tag = "<email:9fc5da563570de50>"
  let context = ParserContext {
    syslog_year: 1970,
    hash_keys: Some((Bytes.from_utf8("bind-fixture-edge"), Bytes.from_utf8("bind-fixture-server")))
  }
  let scrubbed = encode_json_value(result_json(run(spec, TextInput(tag), default_context())))?
  assert_eq(scrubbed,
    """{"matched":true,"fields":{"keep":{"status":"ok","type":"string","value":"#{tag}"},"drop":{"status":"ok","type":"string","value":"#{tag}"},"mask":{"status":"redacted","token":"#{tag}"},"mapped":{"status":"redacted","token":"#{tag}"}}}""")
  let raw = encode_json_value(result_json(run(spec, TextInput("alice@example.com"), context)))?
  assert_eq(raw,
    """{"matched":true,"fields":{"keep":{"status":"ok","type":"string","value":"<user:9fc5da563570de50>"},"drop":{"status":"dropped"},"mask":{"status":"redacted","token":"<secret>"},"mapped":{"status":"ok","type":"enum","value":"fixture"}}}""")
  let masked = encode_json_value(result_json(run(spec, TextInput("<card>"), default_context())))?
  assert_eq(masked,
    """{"matched":true,"fields":{"keep":{"status":"redacted","token":"<card>"},"drop":{"status":"redacted","token":"<card>"},"mask":{"status":"redacted","token":"<card>"},"mapped":{"status":"redacted","token":"<card>"}}}""")
  Ok(())
end

test("input tokens stay intact and newly generated hashes continue through the pipeline") do
  verify(restrictive_transforms())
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

fn exact_unix_seconds() -> Unit!String do
  let spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["positive","negative","maximum"]},"fields":[
    {"name":"positive","from":{"path":"positive"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_s"}]},
    {"name":"negative","from":{"path":"negative"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_s"}]},
    {"name":"maximum","from":{"path":"maximum"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_s"}]}]}
    """
  let input = parse_json_value("""{"positive":1.001,"negative":-1.0019,"maximum":9223372036854775.807}""")?
  check(spec,
    ObjectInput(input),
    """{"matched":true,"fields":{"positive":{"status":"ok","type":"timestamp","value":1001},"negative":{"status":"ok","type":"timestamp","value":-1001},"maximum":{"status":"ok","type":"timestamp","value":9223372036854775807}}}""")
end

test("unix_s scales the original JSON decimal and truncates toward zero") do
  verify(exact_unix_seconds())
end

test("exact Unix seconds accept leading-dot mantissas with signed Int64 bounds") do
  for (raw, expected) in [
    (".5", 500),
    ("-.0009", 0),
    ("+.5e-2", 5),
    ("-.00199999999999999999", -1),
    ("-.5E+000000002", -50000),
    ("-0.00199999999999999999", -1),
    (".9223372036854775807e16", 9223372036854775807),
    ("-.9223372036854775808e16", 0 - 9223372036854775807 - 1),
    (".0e99999999999999999999", 0)
  ] do
    assert_eq(seconds_milliseconds(raw), Ok(expected))
  end
  for raw in [".", "+.", "19.", "19.e2", ".e2", ".5e+", "e2", "-", " .5", ".5 "] do
    assert_eq(seconds_milliseconds(raw), Err("type_mismatch"))
  end
  for raw in [".9223372036854775808e16", "-.9223372036854775809e16"] do
    assert_eq(seconds_milliseconds(raw), Err("int_overflow"))
  end
end

test("direct Unix second transforms retain leading-dot lexemes and normalize invalid time") do
  let rest = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"rest"}]},"fields":[
      {"name":"ts","from":{"hole":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_s"}]}]}
    """
  let float_spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"float"}]},"fields":[
      {"name":"ts","from":{"hole":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_s"}]}]}
    """
  for (raw, millis) in [(".5", 500), ("+.5e-2", 5), ("-.0009", 0), ("-.00199999999999999999", -1)] do
    let expected = """{"matched":true,"fields":{"ts":{"status":"ok","type":"timestamp","value":"""
      <> Int.to_string(millis) <> "}}}"
    verify(check(rest, TextInput(raw), expected))
    verify(check(float_spec, TextInput(raw), expected))
  end
  let invalid = """{"matched":true,"fields":{"ts":{"status":"parse_error","code":"invalid_time"}}}"""
  for raw in [".", "19.", ".e2", ".5e+"] do
    verify(check(rest, TextInput(raw), invalid))
    verify(check(float_spec, TextInput(raw), """{"matched":false}"""))
  end
  verify(check(rest, TextInput(".9223372036854775808e16"), invalid))
end

test("explicit Unix integer formats normalize errors but preserve integer casts") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"rest"}]},"fields":[
      {"name":"ms","from":{"hole":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_ms"}]},
      {"name":"us","from":{"hole":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_us"}]},
      {"name":"ns","from":{"hole":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_ns"}]},
      {"name":"as_int","from":{"hole":"v"},"type":"int","transforms":[{"op":"cast","to":"int"}]}]}
    """
  let overflow = """{"matched":true,"fields":{"ms":{"status":"parse_error","code":"invalid_time"},"us":{"status":"parse_error","code":"invalid_time"},"ns":{"status":"parse_error","code":"invalid_time"},"as_int":{"status":"parse_error","code":"int_overflow"}}}"""
  for lexeme in ["9223372036854775808", "-9223372036854775809"] do
    verify(check(spec, TextInput(lexeme), overflow))
  end
  verify(check(spec,
    TextInput("-1500000.5"),
    """{"matched":true,"fields":{"ms":{"status":"parse_error","code":"invalid_time"},"us":{"status":"parse_error","code":"invalid_time"},"ns":{"status":"parse_error","code":"invalid_time"},"as_int":{"status":"parse_error","code":"cast_failed"}}}"""))
  verify(check(spec,
    TextInput("-1500001"),
    """{"matched":true,"fields":{"ms":{"status":"ok","type":"timestamp","value":-1500001},"us":{"status":"ok","type":"timestamp","value":-1500},"ns":{"status":"ok","type":"timestamp","value":-1},"as_int":{"status":"ok","type":"int","value":"-1500001"}}}"""))
end

test("Unix nanoseconds accept signed Int64 endpoints before division") do
  let spec = """
    {"spec_version":1,"match":{"kind":"text","segments":[{"hole":"v","class":"rest"}]},"fields":[
      {"name":"ns","from":{"hole":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_ns"}]}]}
    """
  verify(check(spec,
    TextInput("9223372036854775807"),
    """{"matched":true,"fields":{"ns":{"status":"ok","type":"timestamp","value":9223372036854}}}"""))
  verify(check(spec,
    TextInput("-9223372036854775808"),
    """{"matched":true,"fields":{"ns":{"status":"ok","type":"timestamp","value":-9223372036854}}}"""))
end

test("explicit Unix integer errors do not change implicit structured timestamps") do
  let spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["v"]},"fields":[
      {"name":"ms","from":{"path":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_ms"}]},
      {"name":"us","from":{"path":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_us"}]},
      {"name":"ns","from":{"path":"v"},"type":"timestamp","transforms":[{"op":"parse_time","format":"unix_ns"}]},
      {"name":"float_ns","from":{"path":"v"},"type":"timestamp","transforms":[{"op":"cast","to":"float"},{"op":"parse_time","format":"unix_ns"}]},
      {"name":"implicit","from":{"path":"v"},"type":"timestamp"},
      {"name":"as_int","from":{"path":"v"},"type":"int","transforms":[{"op":"cast","to":"int"}]}]}
    """
  verify(check(spec,
    ObjectInput(JsonObject([("v", JsonNumber("9223372036854775808"))])),
    """{"matched":true,"fields":{"ms":{"status":"parse_error","code":"invalid_time"},"us":{"status":"parse_error","code":"invalid_time"},"ns":{"status":"parse_error","code":"invalid_time"},"float_ns":{"status":"parse_error","code":"invalid_time"},"implicit":{"status":"parse_error","code":"int_overflow"},"as_int":{"status":"parse_error","code":"int_overflow"}}}"""))
  verify(check(spec,
    ObjectInput(JsonObject([("v", JsonNumber("-1500000.5"))])),
    """{"matched":true,"fields":{"ms":{"status":"parse_error","code":"invalid_time"},"us":{"status":"parse_error","code":"invalid_time"},"ns":{"status":"parse_error","code":"invalid_time"},"float_ns":{"status":"parse_error","code":"invalid_time"},"implicit":{"status":"parse_error","code":"type_mismatch"},"as_int":{"status":"parse_error","code":"cast_failed"}}}"""))
  verify(check(spec,
    ObjectInput(JsonObject([("v", JsonBool(true))])),
    """{"matched":true,"fields":{"ms":{"status":"parse_error","code":"invalid_time"},"us":{"status":"parse_error","code":"invalid_time"},"ns":{"status":"parse_error","code":"invalid_time"},"float_ns":{"status":"parse_error","code":"cast_failed"},"implicit":{"status":"parse_error","code":"type_mismatch"},"as_int":{"status":"ok","type":"int","value":"1"}}}"""))
  verify(check(spec,
    ObjectInput(JsonObject([("v", JsonNumber("1500001"))])),
    """{"matched":true,"fields":{"ms":{"status":"ok","type":"timestamp","value":1500001},"us":{"status":"ok","type":"timestamp","value":1500},"ns":{"status":"ok","type":"timestamp","value":1},"float_ns":{"status":"ok","type":"timestamp","value":1},"implicit":{"status":"ok","type":"timestamp","value":1500001},"as_int":{"status":"ok","type":"int","value":"1500001"}}}"""))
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

fn raw_duplicate_int64() -> Unit!String do
  let spec = """
    {"spec_version":1,"match":{"kind":"object","shape":["v"]},"fields":[
      {"name":"implicit","from":{"path":"v"},"type":"int"},
      {"name":"cast","from":{"path":"v"},"type":"int","transforms":[{"op":"cast","to":"int"}]}]}
    """
  let forward = parse_json_value("""{"v":9007199254740992,"v":9007199254740993}""")?
  let reverse = parse_json_value("""{"v":9007199254740993,"v":9007199254740992}""")?
  check(spec, ObjectInput(forward),
    """{"matched":true,"fields":{"implicit":{"status":"ok","type":"int","value":"9007199254740993"},"cast":{"status":"ok","type":"int","value":"9007199254740993"}}}""")?
  check(spec, ObjectInput(reverse),
    """{"matched":true,"fields":{"implicit":{"status":"ok","type":"int","value":"9007199254740992"},"cast":{"status":"ok","type":"int","value":"9007199254740992"}}}""")
end

test("raw duplicate structured numbers retain the final exact Int64 token") do
  verify(raw_duplicate_int64())
end
