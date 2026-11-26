from CallsiteRoutes import ServiceCallsites, SiteCandidate, SitePattern, index_paths
from HoleClasses import HoleClass
from Matcher import Step, add_template, empty_trie
from ParserRuntime.Transform import FieldResult, FieldType, FieldValue, Transform, default_context
from Record import RawRecord, decode_segment_record
from RecordJson import JsonValue, encode_json_value
from Resolve import (
  EdgeFieldRule,
  EdgeTemplate,
  RouteBundle,
  RouteError,
  RoutePlan,
  SdkTemplate,
  count_route,
  plan_route,
  route_name
)
from RouteKeys import sdk_literal_hash

fn text_steps() -> List<Step> do
  [Literal("order"), Wildcard(HoleClass.Integer), Literal("paid")]
end

fn section5_steps() -> List<Step> do
  [
    Literal("order "),
    Wildcard(HoleClass.Word),
    Literal(" paid "),
    Wildcard(HoleClass.Integer),
    Literal(" in "),
    Wildcard(HoleClass.Integer),
    Literal("ms")
  ]
end

fn bundle() -> RouteBundle!String do
  let rules = Map.from_list([
    ("cents", EdgeFieldRule { field_type: IntType, privacy_transforms: [] }),
    ("password", EdgeFieldRule { field_type: StringType, privacy_transforms: [Drop] })
  ])
  let edge = EdgeTemplate {
    template_id: 10,
    minimum_version: 2,
    versions: Map.from_list([(1, rules), (2, rules), (4, rules)])
  }
  let sdk = SdkTemplate { template_id: 20, strings: ["order ", " paid"] }
  let collision = SdkTemplate { template_id: 21, strings: ["different ", " literals"] }
  let signature = "b012eb446179785ee925dd43d87227757f16c049fc1cd6bf835c2f9125bccca0"
  let release_site = SiteCandidate {
    site_id: "18446744073709551615",
    template_id: 30,
    line: 12,
    end_line: 14,
    column: 8,
    symbol: "checkout",
    pattern: TextSkeleton(text_steps())
  }
  let object_site = SiteCandidate {
    site_id: "32",
    template_id: 32,
    line: 20,
    end_line: 20,
    column: 1,
    symbol: "structured",
    pattern: ObjectSkeleton(signature)
  }
  let section5_site = SiteCandidate {
    site_id: "33",
    template_id: 33,
    line: 24,
    end_line: 24,
    column: 1,
    symbol: "completeCheckout",
    pattern: TextSkeleton(section5_steps())
  }
  let head_site = %{release_site | site_id: "31", template_id: 31}
  let index = ServiceCallsites {
    release_commits: Map.from_list([("r1", "old"), ("r3", "not-indexed")]),
    default_commit: Some("head"),
    paths_by_commit: Map.from_list([
      ("old",
        index_paths(Map.from_list([
          ("src/orders.ts", [release_site, object_site, section5_site]),
          ("Checkout/Orders.swift", [release_site])
        ]))),
      ("head", index_paths(Map.from_list([("src/orders.ts", [head_site])])))
    ])
  }
  let prefix = add_template(empty_trie(), 50, text_steps())?
  let prefix = add_template(prefix, 51, section5_steps())?
  Ok(RouteBundle {
    project_id: 42,
    as_of_snapshot: 7,
    edge_by_service: Map.from_list([("checkout", Map.from_list([("tpl_Edge", edge)]))]),
    sdk_by_hash: Map.from_list([("5035dbe206a3b677", [collision, sdk])]),
    callsites_by_service: Map.from_list([("checkout", index)]),
    object_by_signature: Map.from_list([(signature, 40)]),
    prefix: prefix
  })
end

fn decoded(project :: Int,
  service_name :: String,
  release :: String,
  payload :: String) -> RawRecord!String do
  let header = "{\"project_id\":#{project},\"env\":\"prod\",\"service\":\"#{service_name}\","
    <> "\"release\":\"#{release}\",\"ts\":100,\"observed_ts\":123,\"severity\":9,\"attrs\":{},"
  decode_segment_record(header <> payload <> "}")
end

fn resolved(bundle :: RouteBundle, release :: String, payload :: String) -> RoutePlan!String do
  let record = decoded(42, "checkout", release, payload)?
  case plan_route(bundle, 7, record, default_context()) do
    Ok(plan)
    Err(WrongBundle) -> Err("unexpected bundle rejection")
    Err(InvalidEdge(reason)) -> Err(reason)
    Err(InvalidSdkCapture) -> Err("unexpected SDK arity rejection")
    Err(MatchError(reason)) -> Err(reason)
  end
end

fn check(condition :: Bool, reason :: String) -> Unit!String do
  if condition do
    Ok(())
  else
    Err(reason)
  end
end

fn check_edge(bundle :: RouteBundle) -> RoutePlan!String do
  let edge = resolved(bundle,
    "r1",
    """
    "edge":{"template":"tpl_Edge","parser_version":2,"fields":{"cents":7,"password":"private"}},
    "tpl":{"strings":["order "," paid"],"args":[7]}
    """)?
  case edge do
    EdgeParsed(10, 2, fields) ->
      case (Map.get(fields, "cents"), Map.get(fields, "password")) do
        (Parsed(IntValue(7)), Dropped) -> ()
        _ -> return Err("edge fields bypassed type or privacy checks")
      end
    _ -> return Err("edge did not take precedence over SDK capture")
  end
  let strict = resolved(bundle,
    "r1",
    """"edge":{"template":"tpl_Edge","parser_version":4,"fields":{"cents":8}}""")?
  case strict do
    EdgeParsed(10, 4, _) -> ()
    _ -> return Err("strict edge record did not select its exact published version")
  end
  let valid_edge = """"edge":{"template":"tpl_Edge","parser_version":2,"fields":{"cents":7}}"""
  let other_project = decoded(43, "checkout", "r1", valid_edge)?
  let wrong_snapshot = decoded(42, "checkout", "r1", valid_edge)?
  let wrong_service = decoded(42, "other", "r1", valid_edge)?
  case (plan_route(bundle, 7, other_project, default_context()),
    plan_route(bundle, 8, wrong_snapshot, default_context()),
    plan_route(bundle, 7, wrong_service, default_context())) do
    (Err(WrongBundle), Err(WrongBundle), Err(InvalidEdge(_))) -> ()
    _ -> return Err("edge accepted an unrelated project, snapshot, or service")
  end
  let rejected = [
    """"edge":{"template":"tpl_Edge","parser_version":1,"fields":{}},"body":"order 42 paid"""",
    """"edge":{"template":"tpl_Edge","parser_version":3,"fields":{}}""",
    """"edge":{"template":"tpl_Missing","parser_version":2,"fields":{}}""",
    """"edge":{"template":"tpl_Edge","parser_version":2,"fields":{"cents":"7"}}""",
    """"edge":{"template":"tpl_Edge","parser_version":2,"fields":{"extra":7}}"""
  ]
  for payload in rejected do
    let record = decoded(42, "checkout", "r1", payload)?
    case plan_route(bundle, 7, record, default_context()) do
      Err(InvalidEdge(_)) -> ()
      _ -> return Err("edge fell through or accepted invalid evidence")
    end
  end
  Ok(edge)
end

fn check_sdk(bundle :: RouteBundle) -> (RoutePlan, RoutePlan)!String do
  let sdk = resolved(bundle,
    "r1",
    """
    "body":"order 42 paid","tpl":{"strings":["order "," paid"],"args":[42]},
    "callsite":{"file":"src/orders.ts","line":12}
    """)?
  let registration = resolved(bundle,
    "r1",
    """
    "body":"order 42 paid","tpl":{"strings":["new ",""],"args":[42]},
    "callsite":{"file":"src/orders.ts","line":12}
    """)?
  case (sdk, registration) do
    (SdkTemplateHit(20), RegisterSdkTemplate("c38441aabdb03187", ["new ", ""])) -> ()
    _ -> return Err("SDK hash hit or immediate registration selected the wrong route")
  end
  let unicode = Json.encode_string("☃/\n\0\"")
  let captured = decoded(42,
    "checkout",
    "r1",
    "\"tpl\":{\"strings\":[#{unicode},\"\",\"🧾\"],\"args\":[7,true]}")?
  case plan_route(bundle, 7, captured, default_context()) do
    Ok(RegisterSdkTemplate("0ee35d508964edba", _)) -> ()
    _ -> return Err("literal hash differed from the section 4 evaluator")
  end
  check(sdk_literal_hash(["a", "bc"]) != sdk_literal_hash(["ab", "c"]),
    "literal boundaries must contribute to the hash")?
  let invalid = decoded(42,
    "checkout",
    "r1",
    """"body":"order 42 paid","tpl":{"strings":["order "," paid"],"args":[]}""")?
  case plan_route(bundle, 7, invalid, default_context()) do
    Err(InvalidSdkCapture) -> ()
    _ -> return Err("invalid SDK arity was eligible for registration or fallback")
  end
  Ok((sdk, registration))
end

fn check_callsite(bundle :: RouteBundle) -> RoutePlan!String do
  let body = """"body":"order 42 paid","callsite":{"file":"/build/src/orders.ts","line":13}"""
  let old = resolved(bundle, "r1", body)?
  case old do
    CallsiteHit(30, Some("18446744073709551615"), [capture]) ->
      check(capture.text == "42", "callsite lost the typed capture")?
    _ -> return Err("known release did not select the matching site span")
  end
  let head = resolved(bundle, "unknown", body)?
  let unavailable = resolved(bundle, "r3", body)?
  let mismatch = resolved(bundle,
    "r1",
    """
    "body":"order 42 paid","callsite":{"file":"src/orders.ts","line":12,"column":9}
    """)?
  let wrong_body = resolved(bundle,
    "r1",
    """
    "body":{"order":{"id":42},"tags":[]},"callsite":{"file":"src/orders.ts","line":12}
    """)?
  let symbol = resolved(bundle,
    "r1",
    """
    "body":"order 42 paid","callsite":{"file":"Checkout/Orders.swift","line":100,"function":"checkout"}
    """)?
  let no_path = resolved(bundle,
    "r1",
    """
    "body":"order 42 paid","callsite":{"file":"not-src/orders.ts","line":12}
    """)?
  case (head, unavailable, mismatch, wrong_body, symbol, no_path) do
    (CallsiteHit(31, Some("31"), _), PrefixHit(50, _), MineUnknown, MineUnknown, CallsiteHit(30, _, _), PrefixHit(50, _)) -> Ok(old)
    _ -> Err("release fallback, path, column, body, or symbol widened the callsite candidates")
  end
end

fn check_object(bundle :: RouteBundle) -> RoutePlan!String do
  let object = resolved(bundle,
    "r1",
    """"body":{"tags":[{"not_a_path":true}],"order":{"id":"x"}}""")?
  let permuted = resolved(bundle, "r1", """"body":{"order":{"id":4},"tags":null}""")?
  let duplicate = resolved(bundle,
    "r1",
    """
    "body":{"order":{"other":0},"tags":null,"order":{"id":4}}
    """)?
  let flat = resolved(bundle, "r1", """"body":{"order.id":4,"tags":null}""")?
  let located = resolved(bundle,
    "r1",
    """
    "body":{"order":{"id":4},"tags":null},"callsite":{"file":"src/orders.ts","line":20}
    """)?
  case (object, permuted, duplicate, flat, located) do
    (ObjectShapeHit(40), ObjectShapeHit(40), ObjectShapeHit(40), MineUnknown, CallsiteHit(32, Some("32"), [])) -> Ok(object)
    _ -> Err("object key paths were unstable or bypassed the reported site")
  end
end

fn check_section5(bundle :: RouteBundle) -> Unit!String do
  let body = """"body":"order ord_8f2a paid 1999 in 212ms""""
  let site = resolved(bundle, "r1", body <> ""","callsite":{"file":"src/orders.ts","line":24}""")?
  let prefix = resolved(bundle, "r1", body)?
  let trailing = resolved(bundle, "r1", """"body":"order ord_8f2a paid 1999 in 212ms extra"""")?
  case (site, prefix, trailing) do
    (CallsiteHit(33, Some("33"), site_captures), PrefixHit(51, prefix_captures), MineUnknown) ->
      let expected = [("ord_8f2a", 6, 14), ("1999", 20, 24), ("212", 28, 31)]
      let spans = fn captures -> List.map(captures,
        fn capture -> (capture.text, capture.start, capture.stop) end) end
      check(spans(site_captures) == expected && spans(prefix_captures) == expected,
        "section 5 order captures or byte offsets differ between routes")
    _ -> Err("section 5 order did not resolve through both text routes")
  end
end

fn verify() -> String!String do
  let bundle = bundle()?
  let edge = check_edge(bundle)?
  let (sdk, registration) = check_sdk(bundle)?
  let site = check_callsite(bundle)?
  let object = check_object(bundle)?
  check_section5(bundle)?
  let prefix = resolved(bundle, "r1", """"body":"order 42 paid"""")?
  let miss = resolved(bundle, "r1", """"body":"order far paid"""")?
  case (prefix, miss) do
    (PrefixHit(50, [capture]), MineUnknown) ->
      check(capture.text == "42" && capture.start == 6 && capture.stop == 8,
        "prefix lost the typed capture or original offsets")?
    _ -> return Err("prefix accepted the wrong hole class or missed a valid body")
  end
  let corpus = [edge, sdk, registration, site, object, prefix, miss]
  let counts = List.reduce(corpus, Map.new(), count_route)
  check(Map.size(counts) == 7, "expected seven route counts")?
  check(Map.get(count_route(counts, miss), "miner") == 2, "route counts must accumulate")?
  let counts_json = for plan in corpus do
    let route = route_name(plan)
    let count = Map.get(counts, route)
    check(count == 1, "expected exactly one record for " <> route)?
    (route, JsonNumber(String.from(count)))
  end
  encode_json_value(JsonObject(counts_json))
end

fn main() do
  case verify() do
    Ok(counts) -> println("records_by_route " <> counts)
    Err(reason) ->
      println(reason)
      Process.exit(1)
  end
end
