from CallsiteRoutes import CallsiteDecision, ServiceCallsites, resolve_callsite
from Matcher import Capture, Trie, match_body
from ParserRuntime.Scan import ParserCapture, RedactionToken, contains_inner_edge, json_contains_inner_edge, token_category
from ParserRuntime.Transform import FieldResult, FieldType, ParserContext, Transform, parse_field
from Record import EdgeCapture, RawRecord, TemplateCapture
from RecordJson import JsonValue
from RouteKeys import object_shape_signature, sdk_arity_matches, sdk_literal_hash

pub struct EdgeFieldRule do
  field_type :: FieldType
  privacy_transforms :: List<Transform>
end

pub struct EdgeTemplate do
  template_id :: Int
  minimum_version :: Int
  versions :: Map<Int, Map<String, EdgeFieldRule>>
end

pub struct SdkTemplate do
  template_id :: Int
  strings :: List<String>
end

pub struct RouteBundle do
  project_id :: Int
  as_of_snapshot :: Int
  edge_by_service :: Map<String, Map<String, EdgeTemplate>>
  sdk_by_hash :: Map<String, List<SdkTemplate>>
  callsites_by_service :: Map<String, ServiceCallsites>
  object_by_signature :: Map<String, Int>
  prefix :: Trie
end

pub type RoutePlan do
  EdgeParsed(Int, Int, Map<String, FieldResult>)
  SdkTemplateHit(Int)
  RegisterSdkTemplate(String, List<String>)
  CallsiteHit(Int, Option<String>, List<Capture>)
  ObjectShapeHit(Int)
  PrefixHit(Int, List<Capture>)
  MineUnknown
end

pub type RouteError do
  WrongBundle
  InvalidEdge(String)
  InvalidSdkCapture
  MatchError(String)
end

fn matches_wire_type(value :: JsonValue, target :: FieldType) -> Bool do
  case (value, target) do
    (JsonNull, _) -> true
    (_, JsonType) -> true
    (JsonString(_), StringType) -> true
    (JsonString(_), EnumType) -> true
    (JsonString(text), _) -> token_category(text) != RedactionToken.NoToken
    (JsonNumber(_), IntType) -> true
    (JsonNumber(_), FloatType) -> true
    (JsonNumber(_), TimestampType) -> true
    (JsonBool(_), BoolType) -> true
    _ -> false
  end
end

fn validate_fields(fields :: Map<String, JsonValue>,
  rules :: Map<String, EdgeFieldRule>,
  context :: ParserContext) -> Map<String, FieldResult>!RouteError do
  let entries = for (name, value) in Map.to_list(fields) do
    # The gateway must already have finalized inner-edge tags. The parser
    # redacts them defensively in ordinary captures; an edge route must
    # reject this invalid wire evidence instead, even before a Drop/Mask.
    if contains_inner_edge(name) || json_contains_inner_edge(value) do
      return Err(InvalidEdge("edge field contains an unfinalized inner-edge tag"))
    end
    if !Map.has_key(rules, name) do
      return Err(InvalidEdge("field is absent from this parser version"))
    end
    let rule = Map.get(rules, name)
    if !matches_wire_type(value, rule.field_type) do
      return Err(InvalidEdge("field type differs from this parser version"))
    end
    let typed = parse_field(CapturedValue(value), rule.field_type, [], context)
    case typed do
      ParseFailure(reason) -> return Err(InvalidEdge(reason))
      _ -> ()
    end
    let checked = if List.length(rule.privacy_transforms) == 0 do
      typed
    else
      parse_field(CapturedValue(value), rule.field_type, rule.privacy_transforms, context)
    end
    case checked do
      ParseFailure(reason) -> return Err(InvalidEdge(reason))
      _ -> (name, checked)
    end
  end
  Ok(Map.from_list(entries))
end

## Numeric eligibility is separate from exact membership of the issued bundle.
pub fn edge_version_allowed(version :: Int, minimum :: Int) -> Bool do
  version > 0 && version <= 4294967295 && version >= minimum
end

fn edge_route(bundle :: RouteBundle,
  service_name :: String,
  edge :: EdgeCapture,
  context :: ParserContext) -> RoutePlan!RouteError do
  if !Map.has_key(bundle.edge_by_service, service_name) do
    return Err(InvalidEdge("service has no published edge bundle"))
  end
  let templates = Map.get(bundle.edge_by_service, service_name)
  if !Map.has_key(templates, edge.template) do
    return Err(InvalidEdge("template is absent from the service edge bundle"))
  end
  let entry = Map.get(templates, edge.template)
  let version = edge.parser_version
  if !edge_version_allowed(version, entry.minimum_version)
    || !Map.has_key(entry.versions, version) do
    return Err(InvalidEdge("parser version is absent or below the bundle minimum"))
  end
  let fields = validate_fields(edge.fields, Map.get(entry.versions, version), context)?
  Ok(EdgeParsed(entry.template_id, version, fields))
end

fn same_literals(a :: List<String>, b :: List<String>) -> Bool do
  if List.length(a) != List.length(b) do
    return false
  end
  for i in 0..List.length(a) do
    if List.get(a, i) != List.get(b, i) do
      return false
    end
  end
  true
end

fn sdk_route(bundle :: RouteBundle, tpl :: TemplateCapture) -> RoutePlan!RouteError do
  if !sdk_arity_matches(List.length(tpl.strings), List.length(tpl.args)) do
    return Err(InvalidSdkCapture)
  end
  let key = sdk_literal_hash(tpl.strings)
  if Map.has_key(bundle.sdk_by_hash, key) do
    let candidates = Map.get(bundle.sdk_by_hash, key)
    for candidate in candidates do
      if same_literals(candidate.strings, tpl.strings) do
        return Ok(SdkTemplateHit(candidate.template_id))
      end
    end
  end
  Ok(RegisterSdkTemplate(key, tpl.strings))
end

## Resolve a segment-validated record using the bundle pinned by LoadPlan.
## The caller supplies the parser context for this project.
pub fn plan_route(bundle :: RouteBundle,
  pinned_snapshot :: Int,
  record :: RawRecord,
  context :: ParserContext) -> RoutePlan!RouteError do
  if bundle.project_id <= 0
    || bundle.project_id > 4294967295
    || record.project_id != bundle.project_id
    || pinned_snapshot <= 0
    || pinned_snapshot != bundle.as_of_snapshot do
    return Err(WrongBundle)
  end
  case record.edge do
    Some(edge) -> return edge_route(bundle, record.service_name, edge, context)
    None -> ()
  end
  case record.tpl do
    Some(tpl) -> return sdk_route(bundle, tpl)
    None -> ()
  end
  case record.callsite do
    Some(site) when Map.has_key(bundle.callsites_by_service, record.service_name) ->
      let index = Map.get(bundle.callsites_by_service, record.service_name)
      case resolve_callsite(index, record.release, site, record.body) do
        Err(reason) -> return Err(MatchError(reason))
        Ok(SiteMatch(id, site_id, captures)) -> return Ok(CallsiteHit(id, site_id, captures))
        Ok(RestrictedMiss) -> return Ok(MineUnknown)
        Ok(NoCallsite) -> ()
      end
    _ -> ()
  end
  case record.body do
    Some(JsonObject(members)) ->
      let signature = object_shape_signature(members)
      if Map.has_key(bundle.object_by_signature, signature) do
        Ok(ObjectShapeHit(Map.get(bundle.object_by_signature, signature)))
      else
        Ok(MineUnknown)
      end
    Some(JsonString(text)) ->
      case match_body(bundle.prefix, text) do
        Ok(Some(hit)) -> Ok(PrefixHit(hit.template_id, hit.captures))
        Ok(None) -> Ok(MineUnknown)
        Err(reason) -> Err(MatchError(reason))
      end
    _ -> Ok(MineUnknown)
  end
end

pub fn route_name(plan :: RoutePlan) -> String do
  case plan do
    EdgeParsed(_, _, _) -> "edge"
    SdkTemplateHit(_) -> "sdk_template"
    RegisterSdkTemplate(_, _) -> "sdk_template_new"
    CallsiteHit(_, _, _) -> "callsite"
    ObjectShapeHit(_) -> "object_shape"
    PrefixHit(_, _) -> "prefix_tree"
    MineUnknown -> "miner"
  end
end

pub fn count_route(records_by_route :: Map<String, Int>, plan :: RoutePlan) -> Map<String, Int> do
  let name = route_name(plan)
  let count = if Map.has_key(records_by_route, name) do
    Map.get(records_by_route, name)
  else
    0
  end
  Map.put(records_by_route, name, count + 1)
end
