from HoleClasses import HoleClass
from Matcher import Capture, Match, match_body
from PublishedMatcher import ReleaseSelection, compile_bundle, select_parser
from RegistrySnapshot import BundleKey
from Resolve import RouteBundle

fn spec(template :: String, version :: Int, status :: String, source :: String,
  pattern :: String, fields :: String, sample :: String) -> String do
  "{ \"spec_version\":1,\"template\":\"#{template}\",\"event\":\"checkout.order\","
    <> "\"version\":#{version},\"origin\":\"agent\",\"status\":\"#{status}\","
    <> "\"source\":#{source},\"match\":#{pattern},\"fields\":#{fields},\"tests\":[#{sample}] }"
end

fn sdk(template :: String, version :: Int, status :: String, source :: String, fields :: String) -> String do
  spec(template, version, status, source, "{\"kind\":\"args\",\"strings\":[\"order \",\"\"]}",
    fields, "{\"args\":[17],\"expect\":{}}")
end

fn storage(template :: String, version :: Int, id :: String, fields :: String) -> String do
  "{\"template_id\":\"#{template}\",\"parser_version\":#{version},"
    <> "\"event_type_id\":\"evt_Checkout\",\"template_storage_id\":\"#{id}\","
    <> "\"event_type_storage_id\":\"9223372036854775807\",\"fields\":#{fields}}"
end

fn body(specs :: List<String>, rows :: List<String>) -> String do
  "{\"specs\":[" <> String.join(List.map(specs, Json.encode_string), ",")
    <> "],\"storage\":{\"version\":1,\"parsers\":[" <> String.join(rows, ",") <> "]}}"
end

fn bundle_key() -> BundleKey do
  BundleKey { project_id: 17, version: 20 }
end

fn field_declarations() -> String do
  """
[
  {"id":"fld_Count","type":"int","name":"count","semantic":"count","from":{"arg":0}},
  {"id":"fld_Label","type":"string","name":"label","semantic":"text","from":{"arg":0},"pii":"name"}
]
"""
end

fn field_storage() -> String do
  """
[
  {"field_id":"fld_Count","type":"int","slot":"i12","pii":"none"},
  {"field_id":"fld_Label","type":"string","slot":"s24","pii":"secret"}
]
"""
end

fn check(condition :: Bool, reason :: String) -> Unit!String do
  if condition do Ok(()) else Err(reason) end
end

fn expect_failure(content :: String, message :: String) -> Unit!String do
  case compile_bundle(bundle_key(), content) do
    Ok(_) -> Err("accepted malformed bundle expected to fail with " <> message)
    Err(reason) -> check(String.contains(reason, message), "unexpected compile failure: " <> reason)
  end
end

fn versions_and_fields() -> Unit!String do
  let id = 9007199254740993
  let v1 = sdk("tpl_Order", 1, "active", "{\"kind\":\"sdk_template\"}", field_declarations())
  let renamed = sdk("tpl_Order", 2, "active", "{\"kind\":\"sdk_template\",\"valid_from_commit\":\"f3a2c1b\"}",
    field_declarations())
  let v2 = String.replace(renamed, "checkout.order", "checkout.renamed")
  let v3 = sdk("tpl_Order", 3, "provisional", "{\"kind\":\"sdk_template\"}", field_declarations())
  let metadata = for version in 1..4 do
    storage("tpl_Order", version, "#{id}", field_storage())
  end
  let bundle = compile_bundle(bundle_key(), body([v1, v2, v3], metadata))?
  let template = Map.get(bundle.templates, id)
  check(bundle.routes.project_id == 17 && bundle.routes.as_of_snapshot == 20
    && Map.size(bundle.routes.edge_by_service) == 0 && Map.size(bundle.routes.callsites_by_service) == 0,
    "published routes used unexpected key or authority")?
  check(template.event_type_id == "evt_Checkout"
    && template.event_type_storage_id == 9223372036854775807
    && Map.size(template.versions) == 3, "lost event identity or versions")?
  let p1 = select_parser(bundle, id, KnownReleaseVersion(1))?
  let latest = select_parser(bundle, id, UnknownRelease)?
  let provisional = select_parser(bundle, id, KnownReleaseVersion(3))?
  check(p1.spec_source == v1 && latest.spec_source == v2 && provisional.spec_source == v3
    && latest.valid_from_commit == Some("f3a2c1b"), "lost immutable parser source or release selection")?
  let first = List.get(p1.fields, 0)
  let second = List.get(p1.fields, 1)
  check(first.field_id == "fld_Count" && first.slot == "i12" && first.field_type == "int"
    && second.field_id == "fld_Label" && second.slot == "s24" && second.pii == "secret",
    "storage fields were not returned in declaration order")?
  check(Result.is_err(select_parser(bundle, id, KnownReleaseVersion(4)))
    && Result.is_err(select_parser(bundle, id, UnresolvedRelease)), "unresolved release selected a parser")
end

fn malformed_storage() -> Unit!String do
  let v1 = sdk("tpl_Order", 1, "active", "{\"kind\":\"sdk_template\"}", field_declarations())
  let row = storage("tpl_Order", 1, "9007199254740993", field_storage())
  let good = body([v1], [row])
  expect_failure("{\"specs\":[" <> Json.encode_string(v1) <> "]}", "lacks pinned storage authority")?
  expect_failure(String.replace(good, "\"version\":1,\"parsers\"", "\"version\":2,\"parsers\""),
    "unsupported registry storage version")?
  expect_failure(String.replace(good, "\"version\":1,\"parsers\"", "\"version\":1.0,\"parsers\""),
    "invalid integer version")?
  expect_failure(String.replace(good, "\"storage\":{", "\"storage\":null,\"storage\":{"),
    "invalid registry bundle members")?
  expect_failure(String.replace(good, "\"version\":1,\"parsers\"", "\"version\":1,\"other\":0,\"parsers\""),
    "invalid storage envelope members")?
  expect_failure(body([v1], []), "storage and parser spec counts differ")?
  expect_failure(body([v1, v1], [row, row]), "duplicate template and parser version")?
  expect_failure(body([v1], [String.replace(row, "\"parser_version\":1", "\"parser_version\":2")]),
    "template or version differs")?
  expect_failure(body([v1], [String.replace(row, "tpl_Order", "tpl_Other")]), "template or version differs")?
  expect_failure(body([v1], [String.replace(row, "evt_Checkout", "checkout")]), "invalid storage event type ID")?
  expect_failure(body([v1], [String.replace(row, "\"9007199254740993\"", "9007199254740993")]),
    "expected string")?
  expect_failure(body([v1], [String.replace(row, "9007199254740993", "09223372036854775807")]), "invalid template_storage_id")?
  expect_failure(body([v1], [String.replace(row, "9007199254740993", "9223372036854775808")]), "out of range")?
  expect_failure(body([v1], [storage("tpl_Order", 1, "42", "[]")]), "storage and parser field counts differ")?
  expect_failure(body([v1], [String.replace(row, "fld_Count", "fld_Label")]), "ordered storage field ID or type differs")?
  expect_failure(body([v1], [String.replace(row, "\"int\"", "\"float\"")]), "ordered storage field ID or type differs")?
  expect_failure(body([v1], [String.replace(row, "i12", "i13")]), "invalid slot")?
  expect_failure(body([v1], [String.replace(row, "i12", "actor")]), "invalid slot")?
  expect_failure(body([v1], [String.replace(row, "secret", "invalid")]), "invalid publication PII")?
  let v2 = sdk("tpl_Order", 2, "active", "{\"kind\":\"sdk_template\"}", field_declarations())
  let changed = storage("tpl_Order", 2, "9007199254740993", String.replace(field_storage(), "secret", "name"))
  expect_failure(body([v1, v2], [row, changed]), "conflicting storage metadata for field")?
  let duplicate_slot = String.replace(String.replace(row, "\"i12\"", "\"s24\""), "\"int\"", "\"string\"")
  expect_failure(body([String.replace(v1, "\"int\"", "\"string\"")], [duplicate_slot]),
    "conflicting field IDs for slot")
end

fn conflicting_entries() -> Unit!String do
  let source = "{\"kind\":\"sdk_template\"}"
  let a = sdk("tpl_Order", 1, "active", source, "[]")
  let b = sdk("tpl_Extra", 1, "active", source, "[]")
  let a2 = sdk("tpl_Order", 2, "active", source, "[]")
  let a_storage = storage("tpl_Order", 1, "42", "[]")
  let b_storage = storage("tpl_Extra", 1, "43", "[]")
  let a2_storage = storage("tpl_Order", 2, "42", "[]")
  expect_failure(body([a, b], [a_storage, String.replace(b_storage, "\"43\"", "\"42\"")]),
    "conflicting template storage identity")?
  expect_failure(body([a, a2], [a_storage, String.replace(a2_storage, "\"42\"", "\"43\"")]),
    "conflicting template storage identity")?
  expect_failure(body([a, b], [a_storage, String.replace(b_storage, "evt_Checkout", "evt_Other")]),
    "conflicting event type storage identity")?
  expect_failure(body([a, b], [a_storage, String.replace(b_storage, "9223372036854775807", "33")]),
    "conflicting event type storage identity")?
  let different_event = String.replace(String.replace(a2_storage, "evt_Checkout", "evt_Other"),
    "9223372036854775807", "33")
  expect_failure(body([a, a2], [a_storage, different_event]), "conflicting event type or immutable match pattern")?
  expect_failure(body([a, String.replace(a2, "order ", "other ")], [a_storage, a2_storage]),
    "conflicting event type or immutable match pattern")?
  expect_failure(body([a, b], [a_storage, b_storage]), "ambiguous SDK literal route")?

  let object = "{\"shape\":[\"order.id\"],\"kind\":\"object\"}"
  let expanded = "{\"kind\":\"object\",\"shape\":[\"order\",\"order.id\"]}"
  let input = "{\"object\":{\"order\":{\"id\":17}},\"expect\":{}}"
  let mined = "{\"kind\":\"mined\"}"
  expect_failure(body([
    spec("tpl_Order", 1, "active", mined, object, "[]", input),
    spec("tpl_Extra", 1, "active", mined, expanded, "[]", input)
  ], [a_storage, b_storage]), "ambiguous object shape route")
end

fn prefix_rules() -> Unit!String do
  let source = "{\"kind\":\"mined\"}"
  let broad = "{\"kind\":\"text\",\"segments\":[{\"lit\":\"code=\"},{\"hole\":\"value\"}]}"
  let typed = "{\"kind\":\"text\",\"segments\":[{\"lit\":\"code=\"},{\"class\":\"int\",\"hole\":\"value\"}]}"
  let sample = "{\"line\":\"code=17\",\"expect\":{}}"
  let bundle = compile_bundle(bundle_key(), body([
    spec("tpl_Broad", 1, "active", source, broad, "[]", sample),
    spec("tpl_Equiv", 1, "active", source, String.replace(typed, "value", "equivalent"), "[]", sample),
    spec("tpl_Typed", 1, "active", source, typed, "[]", sample)
  ], [storage("tpl_Broad", 1, "41", "[]"), storage("tpl_Equiv", 1, "43", "[]"),
    storage("tpl_Typed", 1, "42", "[]")]))?
  let int_match = Option.ok_or(match_body(bundle.routes.prefix, "code=17")?, "typed prefix missing")?
  let word_match = Option.ok_or(match_body(bundle.routes.prefix, "code=abc")?, "word prefix missing")?
  check(Map.has_key(bundle.templates, 43)
    && int_match.template_id == 42 && List.head(int_match.captures).text == "17"
    && word_match.template_id == 41 && List.head(word_match.captures).text == "abc",
    "prefix ranking or captures changed")
end

test("published compiler retains each live parser and separate storage metadata") do
  assert_eq(versions_and_fields(), Ok(()))
end

test("published compiler rejects legacy or malformed envelopes") do
  assert_eq(malformed_storage(), Ok(()))
end

test("published compiler rejects identity and route conflicts") do
  assert_eq(conflicting_entries(), Ok(()))
end

test("published compiler uses prefix specificity and captures") do
  assert_eq(prefix_rules(), Ok(()))
end
