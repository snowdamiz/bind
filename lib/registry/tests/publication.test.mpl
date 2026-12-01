from ParserCheck import check_mesh_tests, compare_sql, sql_refusal_allowed
from ParserDraft import ParserDraft, read_draft, valid_publication_number
from ParserResult import confidence_in_range, matches_expectation, same_json, same_sql_value
from ParserRuntime.Transform import default_context
from ParserSql import CompiledParser, compile_parser_sql
from Publish import PublishTarget, advances_version, matches_target
from RecordJson import JsonValue, parse_json_value

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

fn draft_with_tests(tests :: String) -> String do
  """{"spec_version":1,"template":"tpl_Publish","event":"test.publish","version":1,
  "status":"active","origin":"agent","source":{"kind":"mined"},
  "match":{"kind":"args","strings":["",""]},"fields":[
  {"id":"fld_Number","name":"number","type":"int","semantic":"unknown","from":{"arg":0}}],
  "tests":""" <> tests <> "}"
end

fn two_tests() -> String do
  """[{"args":[9223372036854775807.0],"expect":{"number":9.223372036854775807e18}},
      {"args":[-9223372036854775808],"expect":{"number":"-9223372036854775808"}}]"""
end

test("positive UInt32 identities advance without overflow or reuse") do
  for (number, valid) in [
    (-9223372036854775807 - 1, false), (-1, false), (0, false), (1, true),
    (4294967295, true), (4294967296, false), (9223372036854775807, false)
  ] do
    assert_eq(valid_publication_number(number), valid)
  end
  for (prior, candidate, allowed) in [
    (0, 1, true), (1, 1, false), (2, 1, false), (1, 3, true),
    (4294967294, 4294967295, true), (4294967295, 4294967296, false),
    (9223372036854775807, 1, false), (-9223372036854775807 - 1, 0, false)
  ] do
    assert_eq(advances_version(prior, candidate), allowed)
  end
end

fn target_checks() -> Unit!String do
  let draft = read_draft(draft_with_tests(two_tests()))?
  let target = PublishTarget {
    project_id: 1, template_id: "tpl_Publish", event_type_id: "evt_Publish",
    origin: "agent", status: "active", release_commit: None
  }
  assert(matches_target(target, draft))
  assert(!matches_target(%{target | template_id: "tpl_Other"}, draft))
  assert(!matches_target(%{target | origin: "user"}, draft))
  assert(!matches_target(%{target | status: "provisional"}, draft))
  assert(!matches_target(%{target | release_commit: Some("abcdef0")}, draft))
  Ok(())
end

test("template, origin, status, and release must match the authorized target") do
  verify(target_checks())
end

fn check_typed_results() -> Unit!String do
  let integer = parse_json_value("""{"status":"ok","type":"int","value":"9223372036854775807"}""")?
  for (expected, equal) in [
    ("9223372036854775807", true), ("9223372036854775807.0", true),
    ("9.223372036854775807e18", true), ("9223372036854775807.00001", false),
    ("9223372036854775808", false), ("9223372036854775806", false),
    ("\"9223372036854775807\"", true), ("\"09223372036854775807\"", false),
    ("\"9.223372036854775807e18\"", false), ("true", false), ("null", false)
  ] do
    assert_eq(matches_expectation(integer, parse_json_value(expected)?)?, equal)
  end
  let zero = parse_json_value("""{"status":"ok","type":"float","value":"8000000000000000"}""")?
  assert(matches_expectation(zero, JsonNumber("-0.0"))?)
  assert(!matches_expectation(zero, JsonNumber("0.0"))?)
  let boolean = parse_json_value("""{"status":"ok","type":"bool","value":false}""")?
  assert(matches_expectation(boolean, JsonBool(false))?)
  assert(!matches_expectation(boolean, JsonNumber("0"))?)
  for status in ["missing", "dropped", "redacted"] do
    let field = JsonObject([("status", JsonString(status))])
    assert(matches_expectation(field, JsonNull)?)
    assert(!matches_expectation(field, JsonString(""))?)
  end
  let failure = parse_json_value("""{"status":"parse_error","code":"type_mismatch"}""")?
  assert(!matches_expectation(failure, JsonNull)?)
  Ok(())
end

test("typed expectation checks retain exact Int64, signed zero, bool and absence") do
  verify(check_typed_results())
end

fn structural_checks() -> Unit!String do
  let a = parse_json_value("""{"wide":9223372036854775809,"small":1.0e-400,"list":[false,{"x":1}]}""")?
  let b = parse_json_value("""{"list":[false,{"x":1.0}],"small":10e-401,"wide":9223372036854775809.0}""")?
  let c = parse_json_value("""{"wide":9223372036854775809,"small":11e-401,"list":[false,{"x":1}]}""")?
  assert(same_json(a, b))
  assert(same_json(b, a))
  assert(!same_json(a, c))
  assert(!same_json(JsonNumber("9007199254740993"), JsonNumber("9007199254740992")))
  assert(!same_json(JsonArray([JsonNull, JsonBool(false)]), JsonArray([JsonBool(false), JsonNull])))
  assert(!same_json(JsonBool(true), JsonNumber("1")))
  assert(!same_json(JsonString("1"), JsonNumber("1")))
  for (number, allowed) in [
    ("-0", true), ("0", true), ("1", true), ("1.000", true), ("10e-1", true),
    ("0.999999999999999999999999", true), ("1.000000000000000000000001", false),
    ("1e-400", true), ("-1e-400", false), ("1e1", false)
  ] do
    assert_eq(confidence_in_range(number), allowed)
  end
  assert(same_sql_value("int", JsonString("9223372036854775807"), JsonString("9223372036854775807"))?)
  assert(!same_sql_value("int", JsonString("9223372036854775807"), JsonNumber("9223372036854775807"))?)
  assert(same_sql_value("timestamp", JsonNumber("1700000000789"), JsonString("1700000000789"))?)
  assert(!same_sql_value("timestamp", JsonNumber("1700000000789"), JsonNumber("1700000000789"))?)
  assert(same_sql_value("json", a, JsonString("""{"small":10e-401,"wide":9223372036854775809,"list":[false,{"x":1}]}"""))?)
  assert(!same_sql_value("json", a, JsonString("""{"small":0,"wide":9223372036854775809,"list":[false,{"x":1}]}"""))?)
  Ok(())
end

test("structural parity does not round JSON decimals or lose integer strings") do
  verify(structural_checks())
end

fn expect_draft_error(raw :: String, reason :: String) do
  case read_draft(raw) do
    Ok(_) -> panic("invalid draft was accepted")
    Err(error) -> assert(String.contains(error, reason))
  end
end

test("draft validation rejects no tests and ambiguous source members") do
  expect_draft_error(draft_with_tests("[]"), "needs at least one test")
  expect_draft_error(draft_with_tests("""[{"args":[1],"expect":{"number":1,"number":2}}]"""),
    "duplicate JSON member")
  expect_draft_error(draft_with_tests("""[{"args":[1],"expect":{},"unexpected":false}]"""),
    "unknown parser spec property")
end

fn expect_mesh_error(tests :: String, reason :: String) -> Unit!String do
  let draft = read_draft(draft_with_tests(tests))?
  case check_mesh_tests(draft, default_context()) do
    Ok(_) -> panic("failing embedded test was accepted")
    Err(error) -> assert_eq(error, reason)
  end
  Ok(())
end

fn mesh_gate_checks() -> Unit!String do
  let draft = read_draft(draft_with_tests(two_tests()))?
  let results = check_mesh_tests(draft, default_context())?
  assert_eq(List.length(results), 2)
  let expected_first = parse_json_value("""{"number":{"status":"ok","type":"int","value":"9223372036854775807"}}""")?
  let expected_second = parse_json_value("""{"number":{"status":"ok","type":"int","value":"-9223372036854775808"}}""")?
  assert(same_json(List.get(results, 0), expected_first))
  assert(same_json(List.get(results, 1), expected_second))
  expect_mesh_error(
    """[{"args":[1],"expect":{"number":1}},{"args":[2],"expect":{"number":3}}]""",
    "parser test 2: Mesh expectation differs for number")?
  expect_mesh_error(
    """[{"args":[1],"expect":{"number":1}},{"args":[],"expect":{}}]""",
    "parser test 2: Mesh did not match")?
  expect_mesh_error(
    """[{"args":[1],"expect":{"number":1}},{"args":[2],"expect":{"absent":2}}]""",
    "parser test 2: missing absent")?
  Ok(())
end

test("the compiled Mesh gate checks all tests in order and rejects the second failure") do
  verify(mesh_gate_checks())
end

fn check_refusal(raw :: String) -> Unit!String do
  let draft = read_draft(raw)?
  assert(draft.has_json_hole)
  let _ = check_mesh_tests(draft, default_context())?
  case compile_parser_sql(raw) do
    Ok(_) -> panic("balanced JSON hole compiled to SQL")
    Err(reason) -> assert(sql_refusal_allowed(draft.has_json_hole, reason))
  end
  Ok(())
end

fn json_hole_checks() -> Unit!String do
  check_refusal("""
  {"spec_version":1,"template":"tpl_JsonText","event":"test.publish","version":1,
   "status":"active","origin":"agent","source":{"kind":"mined"},
   "match":{"kind":"text","segments":[{"lit":"payload "},{"hole":"data","class":"json"}]},
   "fields":[{"id":"fld_Data","name":"data","type":"json","semantic":"unknown","from":{"hole":"data"}}],
   "tests":[{"line":"payload [1,2]","expect":{"data":[1,2]}}]}
  """)?
  check_refusal("""
  {"spec_version":1,"template":"tpl_JsonMessage","event":"test.publish","version":1,
   "status":"active","origin":"agent","source":{"kind":"mined"},
   "match":{"kind":"object","shape":["msg"],"message":{"path":"msg","segments":[{"hole":"data","class":"json"}]}},
   "fields":[{"id":"fld_Data","name":"data","type":"json","semantic":"unknown","from":{"hole":"data"}}],
   "tests":[{"object":{"msg":"[1,2]"},"expect":{"data":[1,2]}}]}
  """)?
  let ordinary = """
  {"spec_version":1,"template":"tpl_JsonField","event":"test.publish","version":1,
   "status":"active","origin":"agent","source":{"kind":"mined"},
   "match":{"kind":"object","shape":["data"]},
   "fields":[{"id":"fld_Data","name":"data","type":"json","semantic":"unknown","from":{"path":"data"}}],
   "tests":[{"object":{"data":[1,2]},"expect":{"data":[1,2]}}]}
  """
  let draft = read_draft(ordinary)?
  assert(!draft.has_json_hole)
  let _ = compile_parser_sql(ordinary)?
  assert(!sql_refusal_allowed(false, "unsupported_json_hole: refusal"))
  assert(!sql_refusal_allowed(true, "other_error: refusal"))
  assert(!sql_refusal_allowed(true, "unsupported_json_hole"))
  Ok(())
end

test("only the real compiler's validated text and message JSON-hole refusal is allowed") do
  verify(json_hole_checks())
end

fn compare_projection_checks() -> Unit!String do
  let raw = draft_with_tests("""[{"args":["not-int"],"expect":{}}]""")
  let draft = read_draft(raw)?
  let plan = compile_parser_sql(raw)?
  let results = check_mesh_tests(draft, default_context())?
  let fields = List.head(results)
  let matching = parse_json_value("""{"matched":true,"s0":"parse_error","v0":null,"d0":"type_mismatch"}""")?
  compare_sql(plan, fields, matching)?
  for bad in [
    """{"matched":false,"s0":"parse_error","v0":null,"d0":"type_mismatch"}""",
    """{"matched":true,"s0":"missing","v0":null,"d0":null}""",
    """{"matched":true,"s0":"parse_error","v0":"0","d0":"type_mismatch"}""",
    """{"matched":true,"s0":"parse_error","v0":null,"d0":"cast_failed"}""",
    """{"matched":true,"s0":"parse_error","v0":null}"""
  ] do
    case compare_sql(plan, fields, parse_json_value(bad)?) do
      Ok(_) -> panic("SQL projection disagreement accepted")
      Err(_) -> ()
    end
  end
  Ok(())
end

test("pure SQL projection comparator includes unasserted field status and error detail") do
  verify(compare_projection_checks())
end

# Use a real compiled parser and its complete Mesh result. Only the first
# field is asserted by the embedded test; all eleven must agree with SQL.
fn complete_projection_draft() -> String do
  """
  {"spec_version":1,"template":"tpl_Projection","event":"test.publish","version":1,
   "status":"active","origin":"agent","source":{"kind":"sdk_template"},
   "match":{"kind":"object","shape":["wide"]},
   "fields":[
     {"id":"fld_Wide","name":"wide","type":"int","semantic":"unknown","from":{"path":"wide"}},
     {"id":"fld_Zero","name":"signed_zero","type":"float","semantic":"unknown","from":{"path":"zero"}},
     {"id":"fld_Time","name":"at","type":"timestamp","semantic":"unknown","from":{"path":"at"}},
     {"id":"fld_Label","name":"label","type":"string","semantic":"unknown","from":{"path":"label"}},
     {"id":"fld_Flag","name":"flag","type":"bool","semantic":"unknown","from":{"path":"flag"}},
     {"id":"fld_State","name":"state","type":"enum","semantic":"unknown","from":{"path":"state"}},
     {"id":"fld_Payload","name":"payload","type":"json","semantic":"unknown","from":{"path":"payload"}},
     {"id":"fld_Absent","name":"absent","type":"string","semantic":"unknown","from":{"path":"absent"}},
     {"id":"fld_Discarded","name":"discarded","type":"string","semantic":"unknown","from":{"path":"discarded"},
      "transforms":[{"op":"drop"}]},
     {"id":"fld_Masked","name":"masked","type":"string","semantic":"unknown","from":{"path":"masked"},
      "transforms":[{"op":"mask","kind":"secret"}]},
     {"id":"fld_Invalid","name":"invalid","type":"int","semantic":"unknown","from":{"path":"invalid"}}
   ],
   "tests":[{"object":{"wide":9223372036854775807,"zero":-0.0,"at":1700000000789,
     "label":"fixture","flag":false,"state":"ready","payload":{"wide":9007199254740993,"items":[false,1e-7]},
     "discarded":"fixture","masked":"fixture","invalid":"not-int"},"expect":{"wide":9223372036854775807}}]}
  """
end

fn object_entries(value :: JsonValue) -> List<(String, JsonValue)> do
  case value do
    JsonObject(entries) -> entries
    _ -> panic("fixture is not an object")
  end
end

fn replace_member(object :: JsonValue, key :: String, value :: JsonValue) -> JsonValue do
  let entries = for (name, old) in object_entries(object) do
    let cell = if name == key do
      value
    else
      old
    end
    (name, cell)
  end
  JsonObject(entries)
end

fn reject_sql(plan :: CompiledParser, fields :: JsonValue, row :: JsonValue, reason :: String) do
  case compare_sql(plan, fields, row) do
    Ok(_) -> panic("SQL comparator accepted disagreement: " <> reason)
    Err(error) -> assert_eq(error, reason)
  end
end

fn full_projection_checks() -> Unit!String do
  let raw = complete_projection_draft()
  let draft = read_draft(raw)?
  assert_eq(draft.kind, "object")
  assert(!draft.has_json_hole)
  let plan = compile_parser_sql(raw)?
  let results = check_mesh_tests(draft, default_context())?
  let fields = List.head(results)
  let entries = object_entries(fields)
  assert_eq(List.length(entries), 11)
  assert_eq(List.length(plan.fields), 11)
  let row = parse_json_value("""
  {"matched":true,
   "s0":"ok","v0":"9223372036854775807","d0":null,
   "s1":"ok","v1":"8000000000000000","d1":null,
   "s2":"ok","v2":"1700000000789","d2":null,
   "s3":"ok","v3":"fixture","d3":null,
   "s4":"ok","v4":false,"d4":null,
   "s5":"ok","v5":"ready","d5":null,
   "s6":"ok","v6":null,"d6":null,
   "s7":"missing","v7":null,"d7":null,
   "s8":"dropped","v8":null,"d8":null,
   "s9":"redacted","v9":null,"d9":"<secret>",
   "s10":"parse_error","v10":null,"d10":"type_mismatch"}
  """)?
  let row = replace_member(row, "v6", JsonString("""{"items":[false,0.0000001],"wide":9007199254740993.0}"""))
  compare_sql(plan, fields, row)?
  compare_sql(plan, fields, replace_member(row, "matched", JsonNumber("1")))?
  compare_sql(plan, fields, JsonObject(List.reverse(object_entries(row))))?

  for (key, value, reason) in [
    ("matched", JsonBool(false), "ClickHouse match differs"),
    ("matched", JsonNumber("1.0"), "ClickHouse match differs"),
    ("matched", JsonString("1"), "ClickHouse match differs"),
    ("v0", JsonString("9223372036854775806"), "ClickHouse typed value differs for wide"),
    ("v0", JsonNumber("9223372036854775807"), "ClickHouse typed value differs for wide"),
    ("v1", JsonString("0000000000000000"), "ClickHouse typed value differs for signed_zero"),
    ("v1", JsonNumber("-0.0"), "ClickHouse typed value differs for signed_zero"),
    ("v2", JsonNumber("1700000000789"), "ClickHouse typed value differs for at"),
    ("v2", JsonString("1700000000790"), "ClickHouse typed value differs for at"),
    ("v3", JsonString("other"), "ClickHouse typed value differs for label"),
    ("v4", JsonNumber("0"), "ClickHouse typed value differs for flag"),
    ("v4", JsonBool(true), "ClickHouse typed value differs for flag"),
    ("v5", JsonString("READY"), "ClickHouse typed value differs for state"),
    ("v6", JsonString("""{"items":[false,1e-7],"wide":9007199254740992}"""), "ClickHouse typed value differs for payload"),
    ("v6", JsonNull, "ClickHouse typed value differs for payload"),
    ("v6", JsonString("{"), "unexpected end of JSON for payload"),
    ("d3", JsonString("unexpected"), "ClickHouse field detail differs for label"),
    ("s7", JsonString("dropped"), "ClickHouse field status differs for absent"),
    ("v7", JsonString(""), "ClickHouse returned a value for a non-success field for absent"),
    ("d7", JsonString("unexpected"), "ClickHouse field detail differs for absent"),
    ("v8", JsonString("fixture"), "ClickHouse returned a value for a non-success field for discarded"),
    ("d8", JsonString("unexpected"), "ClickHouse field detail differs for discarded"),
    ("v9", JsonString("<secret>"), "ClickHouse returned a value for a non-success field for masked"),
    ("d9", JsonString("<redacted>"), "ClickHouse field detail differs for masked"),
    ("d10", JsonString("cast_failed"), "ClickHouse field detail differs for invalid")
  ] do
    reject_sql(plan, fields, replace_member(row, key, value), reason)
  end
  # Matching value text cannot substitute for the kind declared by the compiler.
  let (first_name, first) = List.head(entries)
  let wrong_kind = replace_member(first, "type", JsonString("string"))
  reject_sql(plan, JsonObject([(first_name, wrong_kind)] ++ List.tail(entries)), row,
    "ClickHouse typed value differs for wide")

  # No field can be omitted, renamed, or reordered, even if unasserted.
  reject_sql(plan, JsonNull, row, "invalid Mesh field results")
  reject_sql(plan, JsonObject(List.tail(entries)), row, "ClickHouse field count differs")
  reject_sql(plan, JsonObject(entries ++ [("extra", first)]), row, "ClickHouse field count differs")
  reject_sql(plan, JsonObject(List.reverse(entries)), row, "ClickHouse field order differs")
  reject_sql(plan, JsonObject([("renamed", first)] ++ List.tail(entries)), row,
    "ClickHouse field order differs")

  let columns = object_entries(row)
  reject_sql(plan, fields, JsonObject(List.tail(columns)), "missing matched")
  reject_sql(plan, fields, JsonObject(columns ++ [("extra", JsonNull)]), "ClickHouse field count differs")
  for (key, reason) in [
    ("s10", "missing s10 for invalid"),
    ("v10", "missing v10 for invalid"),
    ("d10", "missing d10 for invalid")
  ] do
    let fewer = for (name, value) in columns when name != key do (name, value) end
    reject_sql(plan, fields, JsonObject(fewer), "ClickHouse field count differs")
    # Same cardinality is not enough: substituting an extra or duplicate
    # column for a required one must still fail.
    reject_sql(plan, fields, JsonObject(fewer ++ [("extra", JsonNull)]), reason)
    reject_sql(plan, fields, JsonObject(fewer ++ [("matched", JsonBool(true))]), reason)
  end
  Ok(())
end

test("complete SQL parity requires every ordered typed field and every projected column") do
  verify(full_projection_checks())
end

fn callsite_draft() -> String do
  let raw = draft_with_tests(two_tests())
  let raw = String.replace(raw, "\"version\":1", "\"version\":4294967295")
  let raw = String.replace(raw, "\"status\":\"active\"", "\"status\":\"provisional\"")
  let raw = String.replace(raw, "\"origin\":\"agent\"", "\"origin\":\"user\"")
  String.replace(raw, """{"kind":"mined"}""",
    """{"kind":"callsite","repo":"example","path":"fixture.ts","line":2,"valid_from_commit":"abcDEF0"}""")
end

fn draft_acceptance_checks() -> Unit!String do
  let raw = callsite_draft()
  let draft = read_draft(raw)?
  assert_eq(draft.template_id, "tpl_Publish")
  assert_eq(draft.event_name, "test.publish")
  assert_eq(draft.version, 4294967295)
  assert_eq(draft.status, "provisional")
  assert_eq(draft.origin, "user")
  assert_eq(draft.release_commit, Some("abcDEF0"))
  assert_eq(draft.kind, "args")
  assert_eq(draft.strings, ["", ""])
  assert(!draft.has_json_hole)
  assert_eq(List.length(draft.tests), 2)
  let first = List.head(draft.tests)
  assert(same_json(first.sample, JsonArray([JsonNumber("9223372036854775807.0")])))
  let (first_field, first_expected) = List.head(first.expect)
  assert_eq(first_field, "number")
  assert(same_json(first_expected, JsonNumber("9.223372036854775807e18")))
  let second = List.get(draft.tests, 1)
  assert(same_json(second.sample, JsonArray([JsonNumber("-9223372036854775808")])))
  let (second_field, second_expected) = List.head(second.expect)
  assert_eq(second_field, "number")
  assert(same_json(second_expected, JsonString("-9223372036854775808")))
  let results = check_mesh_tests(draft, default_context())?
  assert_eq(List.length(results), 2)

  let text = read_draft("""
  {"spec_version":1,"template":"tpl_Text","event":"test.publish","version":1,
   "status":"active","origin":"agent","source":{"kind":"mined"},
   "match":{"kind":"text","segments":[{"lit":"count "},{"hole":"number","class":"int"}]},
   "fields":[{"id":"fld_Number","name":"number","type":"int","semantic":"count","from":{"hole":"number"}}],
   "tests":[{"line":"count 42","expect":{"number":42}}]}
  """)?
  assert_eq(text.kind, "text")
  assert_eq(text.release_commit, None)
  assert_eq(List.length(text.strings), 0)
  assert(!text.has_json_hole)
  assert(same_json(List.head(text.tests).sample, JsonString("count 42")))
  let _ = check_mesh_tests(text, default_context())?

  # Change exactly one property of an otherwise accepted, executable draft.
  # This distinguishes gate-specific validation from runtime compilation.
  for (old, new, reason) in [
    ("\"spec_version\":1", "\"spec_version\":2", "unsupported spec version"),
    ("\"template\":\"tpl_Publish\"", "\"template\":\"tpl_bad\"", "invalid parser draft identity"),
    ("\"event\":\"test.publish\"", "\"event\":\"Test.Publish\"", "invalid parser draft identity"),
    ("\"version\":4294967295", "\"version\":4294967296", "invalid parser draft identity"),
    ("\"version\":4294967295", "\"version\":0", "invalid parser draft identity"),
    ("\"status\":\"provisional\"", "\"status\":\"retired\"", "invalid parser draft identity"),
    ("\"origin\":\"user\"", "\"origin\":\"unknown\"", "invalid parser draft identity"),
    ("\"kind\":\"callsite\"", "\"kind\":\"unknown\"", "invalid parser source kind"),
    ("\"repo\":\"example\"", "\"repo\":\" \"", "invalid callsite source"),
    ("\"line\":2", "\"line\":0", "invalid callsite source"),
    ("\"valid_from_commit\":\"abcDEF0\"", "\"valid_from_commit\":\"nothex0\"", "invalid source commit"),
    ("\"path\":\"fixture.ts\"", "\"path\":\"fixture.ts\",\"unexpected\":true", "unknown parser spec property"),
    ("\"strings\":[\"\",\"\"]", "\"strings\":[]", "empty args template"),
    ("\"id\":\"fld_Number\"", "\"id\":\"fld_bad\"", "invalid parser field id"),
    ("\"name\":\"number\"", "\"name\":\"BAD\"", "invalid parser identifier"),
    ("\"semantic\":\"unknown\"", "\"semantic\":\"bogus\"", "invalid parser field semantic"),
    ("\"type\":\"int\"", "\"type\":\"bogus\"", "unknown field type"),
    ("\"type\":\"int\"", "\"type\":\"int\",\"pii\":\"bogus\"", "invalid parser field PII class"),
    ("\"type\":\"int\"", "\"type\":\"int\",\"confidence\":1.00000000000000000001", "invalid parser field confidence"),
    ("\"type\":\"int\"", "\"type\":\"int\",\"evidence\":{}", "empty parser field evidence"),
    ("\"type\":\"int\"", "\"type\":\"int\",\"transforms\":[{\"op\":\"unknown\"}]", "unknown parser transform"),
    ("\"type\":\"int\"", "\"type\":\"int\",\"transforms\":[{\"op\":\"drop\",\"extra\":1}]", "unknown parser spec property"),
    ("\"arg\":0", "\"arg\":1", "arg outside template"),
    ("\"args\":[9223372036854775807.0]", "\"line\":\"sample\"", "unknown parser spec property")
  ] do
    let changed = String.replace(raw, old, new)
    assert(changed != raw)
    expect_draft_error(changed, reason)
  end
  let duplicate_id = String.replace(raw, """{"arg":0}}]""",
    """{"arg":0}},{"id":"fld_Number","name":"other","type":"int","semantic":"unknown","from":{"arg":0}}]""")
  assert(duplicate_id != raw)
  expect_draft_error(duplicate_id, "duplicate parser field id")
  let duplicate_name = String.replace(raw, """{"arg":0}}]""",
    """{"arg":0}},{"id":"fld_Other","name":"number","type":"int","semantic":"unknown","from":{"arg":0}}]""")
  assert(duplicate_name != raw)
  expect_draft_error(duplicate_name, "duplicate field: number")
  let object = complete_projection_draft()
  expect_draft_error(String.replace(object, """["wide"]""", """["wide","wide"]"""),
    "duplicate object shape path")
  expect_draft_error(String.replace(object, """["wide"]""", """["wide..bad"]"""),
    "invalid parser key path")
  expect_draft_error(String.replace(object, "\"wide\":9007199254740993", "\"wide\":1,\"wide\":2"),
    "duplicate JSON member")
  Ok(())
end

test("draft acceptance preserves identity, source, match and tests and requires every validator") do
  verify(draft_acceptance_checks())
end
