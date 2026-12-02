from Matcher import Step, add_template, empty_trie
from ParserRuntime.Transform import FieldResult, FieldType, FieldValue, Transform, ParserContext, default_context
from Record import RawRecord, decode_segment_record
from RecordJson import JsonValue
from Resolve import EdgeFieldRule, EdgeTemplate, RouteBundle, RouteError, RoutePlan, SdkTemplate, edge_version_allowed, plan_route
from RouteKeys import sdk_literal_hash

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

fn inner_tag() -> String do
  "<email:~" <> String.repeat("a", 64) <> ">"
end

fn field_rule(kind :: FieldType, transforms :: List<Transform>) -> EdgeFieldRule do
  EdgeFieldRule { field_type: kind, privacy_transforms: transforms }
end

fn bundle(minimum :: Int) -> RouteBundle!String do
  let rules = Map.from_list([
    ("cents", field_rule(IntType, [])),
    ("ok", field_rule(BoolType, [])),
    ("text", field_rule(StringType, [])),
    ("payload", field_rule(JsonType, [])),
    ("ratio", field_rule(FloatType, [])),
    ("when", field_rule(TimestampType, [])),
    ("label", field_rule(EnumType, [])),
    ("private", field_rule(StringType, [Drop])),
    ("protected_int", field_rule(IntType, [Drop])),
    ("email", field_rule(StringType, [Hash("email")])),
    ("masked", field_rule(StringType, [MaskToken("<secret>")])),
    # Include a tagged field name deliberately to exercise validation even
    # if an erroneous bundle happens to declare that name.
    (inner_tag(), field_rule(StringType, []))
  ])
  let edge = EdgeTemplate {
    template_id: 10,
    minimum_version: minimum,
    # Invalid numeric entries are deliberate: the numeric gate must reject
    # them even if membership alone would succeed.
    versions: Map.from_list([(-1, rules), (0, rules), (1, rules), (2, rules),
      (4294967295, rules), (4294967296, rules)])
  }
  let sdk = SdkTemplate { template_id: 20, strings: ["paid ", ""] }
  let collision = SdkTemplate { template_id: 21, strings: ["different ", ""] }
  let prefix = add_template(empty_trie(), 50, [Literal("paid 12")])?
  Ok(RouteBundle {
    project_id: 42,
    as_of_snapshot: 7,
    edge_by_service: Map.from_list([("checkout", Map.from_list([("tpl_Edge", edge)]))]),
    sdk_by_hash: Map.from_list([(sdk_literal_hash(sdk.strings), [collision, sdk])]),
    callsites_by_service: Map.new(),
    object_by_signature: Map.new(),
    prefix: prefix
  })
end

fn record(payload :: String) -> RawRecord!String do
  decode_segment_record(
    """{"project_id":42,"env":"prod","service":"checkout","release":"r1","ts":1,"observed_ts":2,"severity":9,"attrs":{}"""
    <> payload <> "}")
end

fn edge_record(version :: Int, fields :: String) -> RawRecord!String do
  # Both lower-priority routes could match if edge validation fell through.
  record(""","body":"paid 12","tpl":{"strings":["paid ",""],"args":[12]},"edge":{"template":"tpl_Edge","parser_version":"""
    <> Int.to_string(version) <> ""","fields":""" <> fields <> "}")
end

fn edge_fields(routes :: RouteBundle, raw :: RawRecord, version :: Int,
  context :: ParserContext) -> Map<String, FieldResult>!String do
  case plan_route(routes, 7, raw, context) do
    Ok(EdgeParsed(10, selected, fields)) when selected == version -> Ok(fields)
    Err(InvalidEdge(reason)) -> Err(reason)
    _ -> Err("expected exact edge route")
  end
end

fn reject_edge(routes :: RouteBundle, raw :: RawRecord) -> Unit!String do
  case plan_route(routes, 7, raw, default_context()) do
    Err(InvalidEdge(_)) -> Ok(())
    _ -> Err("invalid edge evidence was accepted or fell through")
  end
end

test("edge version eligibility requires a positive UInt32 at or above the minimum") do
  let max = 9223372036854775807
  let min = -9223372036854775807 - 1
  for (version, minimum, expected) in [
    (min, min, false), (-1, -2, false), (0, 0, false), (0, min, false),
    (1, min, true), (1, 2, false), (2, 2, true), (3, 2, true),
    (4294967295, 4294967295, true), (4294967296, 1, false),
    (4294967295, 4294967296, false), (max, 1, false), (1, max, false)
  ] do
    assert_eq(edge_version_allowed(version, minimum), expected)
  end
end

fn check_versions() -> Unit!String do
  let routes = bundle(2)?
  for version in [1, 3, 4294967296] do
    reject_edge(routes, edge_record(version, "{}")?)?
  end
  let permissive = bundle(0)?
  for version in [-1, 0] do
    reject_edge(permissive, edge_record(version, "{}")?)?
  end
  for version in [2, 4294967295] do
    let fields = edge_fields(routes, edge_record(version, "{}")?, version, default_context())?
    assert_eq(Map.size(fields), 0)
  end
  let raw = edge_record(2, "{}")?
  reject_edge(routes, %{raw | service_name: "other"})?
  case (plan_route(routes, 8, raw, default_context()),
    plan_route(routes, 7, %{raw | project_id: 43}, default_context())) do
    (Err(WrongBundle), Err(WrongBundle)) -> Ok(())
    _ -> Err("invalid scope reached edge selection")
  end
end

test("the actual edge route checks numeric eligibility, issued membership and scope") do
  verify(check_versions())
end

fn check_sdk() -> Unit!String do
  let routes = bundle(2)?
  for args in ["[12]", "[null]", """[{"n":12}]"""] do
    let raw = record(""","tpl":{"strings":["paid ",""],"args":""" <> args <> "}")?
    case plan_route(routes, 7, raw, default_context()) do
      Ok(SdkTemplateHit(20)) -> ()
      _ -> return Err("SDK alias matched the wrong literal parts")
    end
  end
  for capture in [
    """{"strings":[],"args":[]}""",
    """{"strings":["paid ",""],"args":[]}""",
    """{"strings":["paid ",""],"args":[12,13]}"""
  ] do
    let raw = record(""","body":"paid 12","tpl":""" <> capture)?
    case plan_route(routes, 7, raw, default_context()) do
      Err(InvalidSdkCapture) -> ()
      _ -> return Err("invalid SDK arity registered or fell through")
    end
  end
  let literal = record(""","body":"paid 12","tpl":{"strings":["paid 12"],"args":[]}""")?
  case plan_route(routes, 7, literal, default_context()) do
    Ok(RegisterSdkTemplate(hash, ["paid 12"])) ->
      assert_eq(hash, sdk_literal_hash(["paid 12"]))
      Ok(())
    _ -> Err("zero-argument SDK miss did not register")
  end
end

test("the actual SDK route uses arity and compares full literals after a hash hit") do
  verify(check_sdk())
end

fn check_inner_tags() -> Unit!String do
  let routes = bundle(2)?
  let tag = Json.encode_string(inner_tag())
  let embedded = Json.encode_string("prefix " <> inner_tag() <> " suffix")
  for fields in [
    """{"text":""" <> tag <> "}",
    """{"text":""" <> embedded <> "}",
    """{"private":""" <> embedded <> "}",
    """{"masked":""" <> tag <> "}",
    """{"cents":""" <> tag <> "}",
    """{"payload":[{"value":""" <> embedded <> "}]}",
    """{"payload":{"nested":[{"value":""" <> tag <> "}]}}",
    """{"payload":{""" <> tag <> ":null}}",
    """{"payload":{"x":""" <> tag <> ""","x":null}}""",
    """{"payload":{"x":{"nested":""" <> tag <> """},"x":null}}""",
    "{" <> tag <> """:"ordinary"}"""
  ] do
    let raw = edge_record(2, fields)?
    case plan_route(routes, 7, raw, default_context()) do
      Err(InvalidEdge("edge field contains an unfinalized inner-edge tag")) -> ()
      _ -> return Err("unfinalized inner-edge tag was not rejected before transforms")
    end
  end
  Ok(())
end

test("edge rejects exact, embedded, nested, overwritten and key-position inner-edge tags") do
  verify(check_inner_tags())
end

fn check_field_results() -> Unit!String do
  let routes = bundle(2)?
  let raw = edge_record(2,
    """{"cents":"<card>","ok":null,"email":"<email:9f2c41d07a3b55e1>","text":"<card>",
      "private":"raw private","masked":"raw secret","payload":{"nested":["<card>","<email:9f2c41d07a3b55e1>"]},
      "label":"ready","protected_int":"<email:9f2c41d07a3b55e1>"}""")?
  # No hash keys are needed for a finalized tag, even on a Hash field.
  let fields = edge_fields(routes, raw, 2, default_context())?
  case (Map.get(fields, "cents"), Map.get(fields, "ok"), Map.get(fields, "email"),
    Map.get(fields, "text"), Map.get(fields, "protected_int")) do
    (Redacted("<card>"), Missing, Parsed(StringValue("<email:9f2c41d07a3b55e1>")),
      Redacted("<card>"), Redacted("<email:9f2c41d07a3b55e1>")) -> ()
    _ -> return Err("edge validation changed missing or finalized field results")
  end
  case (Map.get(fields, "private"), Map.get(fields, "masked"),
    Map.get(fields, "payload"), Map.get(fields, "label")) do
    (Dropped, Redacted("<secret>"),
      Parsed(JsonField(JsonObject([("nested", JsonArray([JsonString("<card>"),
        JsonString("<email:9f2c41d07a3b55e1>")]))]))),
      Parsed(EnumValue("ready"))) -> ()
    _ -> return Err("edge validation changed typed or transformed field results")
  end
  assert_eq(Map.size(fields), 9)
  assert(!Map.has_key(fields, "ratio"))
  let unhashed = edge_record(2, """{"email":"alice@example.com"}""")?
  reject_edge(routes, unhashed)?
  let context = ParserContext {
    syslog_year: 1970,
    hash_keys: Some((Bytes.from_utf8("bind-fixture-edge"), Bytes.from_utf8("bind-fixture-server")))
  }
  let hashed = edge_fields(routes, unhashed, 2, context)?
  case Map.get(hashed, "email") do
    Parsed(StringValue("<email:9fc5da563570de50>")) -> Ok(())
    _ -> Err("ordinary edge field did not apply current privacy transform")
  end
end

test("edge preserves finalized tokens, missing/null and current privacy FieldResults") do
  verify(check_field_results())
end

fn check_numeric_fields() -> Unit!String do
  let routes = bundle(2)?
  for fields in [
    """{"cents":9223372036854775808}""",
    """{"cents":-9223372036854775809}""",
    """{"cents":9007199254740993.01}""",
    """{"cents":"12"}""",
    """{"when":9223372036854775808}""",
    """{"when":1.5}""",
    """{"when":"2020-01-01T00:00:00Z"}""",
    """{"ratio":1e9999}""",
    """{"ratio":"1.25"}""",
    """{"ok":0}""",
    """{"ok":"true"}""",
    """{"text":12}""",
    """{"label":true}""",
    """{"protected_int":9223372036854775808}""",
    """{"protected_int":"12"}""",
    """{"unexpected":true}"""
  ] do
    reject_edge(routes, edge_record(2, fields)?)?
  end
  for (number, expected) in [
    ("9223372036854775807", 9223372036854775807),
    ("-9223372036854775808", -9223372036854775807 - 1),
    ("9.007199254740993e15", 9007199254740993)
  ] do
    let raw = edge_record(2, """{"cents":""" <> number <> ""","when":"""
      <> number <> ""","ratio":1.25,"ok":true,"protected_int":12}""")?
    let fields = edge_fields(routes, raw, 2, default_context())?
    case (Map.get(fields, "cents"), Map.get(fields, "when"), Map.get(fields, "ratio"),
      Map.get(fields, "ok"), Map.get(fields, "protected_int")) do
      (Parsed(IntValue(n)), Parsed(TimestampValue(ms)), Parsed(FloatValue(ratio)),
        Parsed(BoolValue(true)), Dropped) ->
        assert_eq(n, expected)
        assert_eq(ms, expected)
        assert(ratio == 1.25)
      _ -> return Err("edge parser lost exact numeric or transformed values")
    end
  end
  Ok(())
end

test("edge enforces parser numeric bounds and wire types before privacy transforms") do
  verify(check_numeric_fields())
end
