from ParserCheck import check_mesh_tests, compare_sql, sql_refusal_allowed
from ParserDraft import ParserDraft, read_draft, valid_publication_number
from ParserResult import confidence_in_range, matches_expectation, same_json, same_sql_value
from ParserRuntime.Transform import default_context
from ParserSql import compile_parser_sql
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
