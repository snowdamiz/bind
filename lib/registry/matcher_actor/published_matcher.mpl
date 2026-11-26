from HoleClasses import HoleClass
from Matcher import Step, add_template, empty_trie
from Parser import ParserSpec
from ParserDraft import read_draft
from ParserRuntime.Value import array_property, optional_string, property, required, string, string_property, strings
from RecordJson import JsonValue, encode_json_value, parse_json_value
from RegistrySnapshot import BundleKey
from Resolve import RouteBundle, SdkTemplate
from RouteKeys import object_shape_signature, sdk_literal_hash

pub struct StorageField do
  field_id :: String
  field_type :: String
  slot :: String
  pii :: String
end deriving(Eq)

pub struct PublishedParser do
  version :: Int
  status :: String
  valid_from_commit :: Option<String>
  spec_source :: String
  spec :: ParserSpec
  fields :: List<StorageField>
  has_protected_fields :: Bool
  requires_hash_keys :: Bool
end

pub struct PublishedTemplate do
  template_id :: String
  event_type_id :: String
  event_type_storage_id :: Int
  versions :: Map<Int, PublishedParser>
end

pub struct PublishedMatcher do
  routes :: RouteBundle
  templates :: Map<Int, PublishedTemplate>
end

pub type ReleaseSelection do
  KnownReleaseVersion(Int)
  UnknownRelease
  UnresolvedRelease
end

struct Ids do
  by_stable_id :: Map<String, Int>
  by_storage_id :: Map<Int, String>
end

struct Compilation do
  matcher :: PublishedMatcher
  templates :: Ids
  events :: Ids
  patterns :: Map<Int, String>
  fields :: Map<String, (String, StorageField)>
  slots :: Map<(String, String), String>
end

fn bind_id(ids :: Ids, stable_id :: String, storage_id :: Int, label :: String) -> Ids!String do
  if (Map.has_key(ids.by_stable_id, stable_id) && Map.get(ids.by_stable_id, stable_id) != storage_id)
    || (Map.has_key(ids.by_storage_id, storage_id) && Map.get(ids.by_storage_id, storage_id) != stable_id) do
    return Err("conflicting " <> label <> " storage identity")
  end
  Ok(Ids {
    by_stable_id: Map.put(ids.by_stable_id, stable_id, storage_id),
    by_storage_id: Map.put(ids.by_storage_id, storage_id, stable_id)
  })
end

fn exact_members(value :: JsonValue, keys :: List<String>, label :: String) -> Unit!String do
  case value do
    JsonObject(entries) when List.length(entries) == List.length(keys) ->
      for key in keys do
        if Option.is_none(property(value, key)) do
          return Err("invalid " <> label <> " members")
        end
      end
      Ok(())
    _ -> Err("invalid " <> label <> " members")
  end
end

fn decimal_id(value :: JsonValue, key :: String) -> Int!String do
  let digits = string_property(value, key)?
  if !Regex.is_match(~r/\A[1-9][0-9]{0,18}\z/, digits) do
    return Err("invalid " <> key <> " decimal ID")
  end
  Option.ok_or(String.to_int(digits), "out of range " <> key <> " decimal ID")
end

fn integer_property(value :: JsonValue, key :: String) -> Int!String do
  case required(value, key)? do
    JsonNumber(token) when Regex.is_match(~r/\A[1-9][0-9]*\z/, token) ->
      Option.ok_or(String.to_int(token), "out of range " <> key)
    _ -> Err("invalid integer " <> key)
  end
end

fn allowed_slot(slot :: String, field_type :: String) -> Bool do
  if slot == "extra" do
    return true
  end
  case field_type do
    "string" -> slot == "actor" || slot == "account"
      || Regex.is_match(~r/\As(0[1-9]|1[0-9]|2[0-4])\z/, slot)
    "enum" -> Regex.is_match(~r/\As(0[1-9]|1[0-9]|2[0-4])\z/, slot)
    "int" -> Regex.is_match(~r/\Ai(0[1-9]|1[0-2])\z/, slot)
    "float" -> Regex.is_match(~r/\Af(0[1-9]|1[0-2])\z/, slot)
    "bool" -> Regex.is_match(~r/\Ab0[1-4]\z/, slot)
    "timestamp" -> Regex.is_match(~r/\At0[1-4]\z/, slot)
    _ -> false
  end
end

fn read_field(declaration :: JsonValue, storage :: JsonValue) -> StorageField!String do
  exact_members(storage, ["field_id", "slot", "type", "pii"], "storage field")?
  let id = string_property(storage, "field_id")?
  let field_type = string_property(storage, "type")?
  if id != string_property(declaration, "id")? || field_type != string_property(declaration, "type")? do
    return Err("ordered storage field ID or type differs from parser declaration")
  end
  let slot = string_property(storage, "slot")?
  if !allowed_slot(slot, field_type) do
    return Err("invalid slot for storage field " <> id)
  end
  let pii = string_property(storage, "pii")?
  if !List.contains(
    ["none", "pseudonymous_id", "email", "phone", "ip", "name", "address", "secret", "free_text"],
    pii) do
    return Err("invalid publication PII class for storage field " <> id)
  end
  Ok(StorageField { field_id: id, field_type: field_type, slot: slot, pii: pii })
end

fn remember_field(state :: Compilation, event :: String, field :: StorageField) -> Compilation!String do
  let id = field.field_id
  let identity = (event, field)
  if Map.has_key(state.fields, id) && Map.get(state.fields, id) != identity do
    return Err("conflicting storage metadata for field " <> id)
  end
  let slot = (event, field.slot)
  let slots = if field.slot == "extra" do
    state.slots
  else
    if Map.has_key(state.slots, slot) && Map.get(state.slots, slot) != id do
      return Err("conflicting field IDs for slot " <> field.slot)
    end
    Map.put(state.slots, slot, id)
  end
  Ok(%{state | fields: Map.put(state.fields, id, identity), slots: slots})
end

fn insert_path(members :: Map<String, JsonValue>, path :: List<String>) -> Map<String, JsonValue> do
  case path do
    [key] ->
      if Map.has_key(members, key) do
        members
      else
        Map.put(members, key, JsonNull)
      end
    key :: rest ->
      let children = if Map.has_key(members, key) do
        case Map.get(members, key) do
          JsonObject(entries) -> Map.from_list(entries)
          _ -> Map.new()
        end
      else
        Map.new()
      end
      Map.put(members, key, JsonObject(Map.to_list(insert_path(children, rest))))
    [] -> members
  end
end

fn prefix_step(segment :: JsonValue) -> Step!String do
  case property(segment, "lit") do
    Some(lit) -> Ok(Literal(string(lit)?))
    None ->
      case optional_string(segment, "class", "word")? do
        "word" -> Ok(Wildcard(HoleClass.Word))
        "int" -> Ok(Wildcard(HoleClass.Integer))
        "float" -> Ok(Wildcard(HoleClass.Decimal))
        "uuid" -> Ok(Wildcard(HoleClass.Uuid))
        "hex" -> Ok(Wildcard(HoleClass.Hex))
        "ip" -> Ok(Wildcard(HoleClass.Ip))
        "time" -> Ok(Wildcard(HoleClass.Time))
        "quoted" -> Ok(Wildcard(HoleClass.Quoted))
        "json" -> Ok(Wildcard(HoleClass.JsonValue))
        "until" -> Ok(Wildcard(HoleClass.Until))
        "rest" -> Ok(Wildcard(HoleClass.Rest))
        _ -> Err("unknown prefix hole class")
      end
  end
end

fn index_route(routes :: RouteBundle, id :: Int, kind :: String,
  pattern :: JsonValue, literals :: List<String>) -> RouteBundle!String do
  case kind do
    "args" ->
      let hash = sdk_literal_hash(literals)
      let candidates = if Map.has_key(routes.sdk_by_hash, hash) do
        Map.get(routes.sdk_by_hash, hash)
      else
        []
      end
      for candidate in candidates do
        if candidate.strings == literals do
          return Err("ambiguous SDK literal route for template IDs #{candidate.template_id} and #{id}")
        end
      end
      let entry = SdkTemplate { template_id: id, strings: literals }
      Ok(%{routes | sdk_by_hash: Map.put(routes.sdk_by_hash, hash, [entry] ++ candidates)})
    "object" ->
      let paths = strings(array_property(pattern, "shape")?)?
      let members = List.reduce(paths, Map.new(), fn(acc, path) -> insert_path(acc, String.split(path, ".")) end)
      let signature = object_shape_signature(Map.to_list(members))
      if Map.has_key(routes.object_by_signature, signature) do
        let other = Map.get(routes.object_by_signature, signature)
        return Err("ambiguous object shape route for template IDs #{other} and #{id}")
      end
      Ok(%{routes | object_by_signature: Map.put(routes.object_by_signature, signature, id)})
    "text" ->
      let steps = for segment in array_property(pattern, "segments")? do
        prefix_step(segment)?
      end
      Ok(%{routes | prefix: add_template(routes.prefix, id, steps)?})
    _ -> Err("unknown published match kind")
  end
end

# Match patterns have ordered arrays and unordered properties in PostgreSQL.
fn canonical_pattern(value :: JsonValue) -> JsonValue do
  case value do
    JsonObject(entries) ->
      let ordered = List.sort(entries, fn(left, right) do
        let (a, _) = left
        let (b, _) = right
        if a < b do
          -1
        else if a == b do
          0
        else
          1
        end
      end)
      JsonObject(for (name, child) in ordered do
        (name, canonical_pattern(child))
      end)
    JsonArray(items) -> JsonArray(List.map(items, canonical_pattern))
    _ -> value
  end
end

fn uses_hash(field :: JsonValue) -> Bool do
  case property(field, "transforms") do
    Some(JsonArray(ops)) ->
      List.any(ops, fn op -> property(op, "op") == Some(JsonString("hash")) end)
    _ -> false
  end
end

fn compile_entry(state :: Compilation, raw :: String, storage :: JsonValue) -> Compilation!String do
  exact_members(storage, ["template_id", "event_type_id", "parser_version",
    "template_storage_id", "event_type_storage_id", "fields"], "storage parser")?
  let draft = read_draft(raw)?
  let spec = parse_json_value(raw)?
  let template = string_property(storage, "template_id")?
  let event = string_property(storage, "event_type_id")?
  if template != draft.template_id || integer_property(storage, "parser_version")? != draft.version do
    return Err("storage parser template or version differs from parser declaration")
  end
  if !Regex.is_match(~r/\Aevt_[A-Za-z0-9]+\z/, event) do
    return Err("invalid storage event type ID")
  end
  let id = decimal_id(storage, "template_storage_id")?
  let event_id = decimal_id(storage, "event_type_storage_id")?
  let templates = bind_id(state.templates, template, id, "template")?
  let events = bind_id(state.events, event, event_id, "event type")?
  let state = %{state | templates: templates, events: events}

  let declarations = array_property(spec, "fields")?
  let metadata = array_property(storage, "fields")?
  if List.length(declarations) != List.length(metadata) do
    return Err("storage and parser field counts differ")
  end
  let fields = for (declaration, entry) in List.zip(declarations, metadata) do
    read_field(declaration, entry)?
  end
  let state = List.reduce(fields, Ok(state), fn(result, field) -> remember_field(result?, event, field) end)?
  let parser = PublishedParser {
    version: draft.version,
    status: draft.status,
    valid_from_commit: draft.release_commit,
    spec_source: raw,
    spec: draft.mesh,
    fields: fields,
    has_protected_fields: List.any(fields, fn field -> field.pii != "none" end),
    requires_hash_keys: List.any(declarations, uses_hash)
  }

  let matcher = state.matcher
  let pattern = required(spec, "match")?
  let identity = encode_json_value(canonical_pattern(pattern))?
  if Map.has_key(matcher.templates, id) do
    let prior = Map.get(matcher.templates, id)
    if prior.event_type_id != event || Map.get(state.patterns, id) != identity do
      return Err("conflicting event type or immutable match pattern for template " <> template)
    end
    if Map.has_key(prior.versions, draft.version) do
      return Err("duplicate template and parser version")
    end
    let updated = %{prior | versions: Map.put(prior.versions, draft.version, parser)}
    return Ok(%{state | matcher: %{matcher | templates: Map.put(matcher.templates, id, updated)}})
  end
  let routes = index_route(matcher.routes, id, draft.kind, pattern, draft.strings)?
  let entry = PublishedTemplate {
    template_id: template,
    event_type_id: event,
    event_type_storage_id: event_id,
    versions: Map.put(Map.new(), draft.version, parser)
  }
  Ok(%{state |
    matcher: %{matcher | routes: routes, templates: Map.put(matcher.templates, id, entry)},
    patterns: Map.put(state.patterns, id, identity)
  })
end

pub fn compile_bundle(key :: BundleKey, body :: String) -> PublishedMatcher!String do
  if key.project_id < 1 || key.project_id > 4294967295 || key.version < 1 do
    return Err("invalid registry bundle key")
  end
  let envelope = parse_json_value(body)?
  if Option.is_none(property(envelope, "storage")) do
    exact_members(envelope, ["specs"], "registry bundle")?
    let _ = array_property(envelope, "specs")?
    return Err("legacy specs-only registry bundle lacks pinned storage authority")
  end
  exact_members(envelope, ["specs", "storage"], "registry bundle")?
  let storage = required(envelope, "storage")?
  exact_members(storage, ["version", "parsers"], "storage envelope")?
  if integer_property(storage, "version")? != 1 do
    return Err("unsupported registry storage version")
  end
  let specs = array_property(envelope, "specs")?
  let metadata = array_property(storage, "parsers")?
  if List.length(specs) != List.length(metadata) do
    return Err("storage and parser spec counts differ")
  end
  let routes = RouteBundle {
    project_id: key.project_id,
    as_of_snapshot: key.version,
    edge_by_service: Map.new(),
    sdk_by_hash: Map.new(),
    callsites_by_service: Map.new(),
    object_by_signature: Map.new(),
    prefix: empty_trie()
  }
  let empty_ids = Ids { by_stable_id: Map.new(), by_storage_id: Map.new() }
  let initial = Compilation {
    matcher: PublishedMatcher { routes: routes, templates: Map.new() },
    templates: empty_ids,
    events: empty_ids,
    patterns: Map.new(),
    fields: Map.new(),
    slots: Map.new()
  }
  let entries = List.enumerate(List.zip(specs, metadata))
  let result = List.reduce(entries, Ok(initial), fn(result, entry) do
    let state = result?
    let (i, (source, storage)) = entry
    let raw = string(source)?
    case compile_entry(state, raw, storage) do
      Ok(next) -> Ok(next)
      Err(reason) -> Err("registry parser entry #{i}: " <> reason)
    end
  end)?
  Ok(result.matcher)
end

## Adapter for ProjectMatcher.CompileBundle.
pub fn compile_routes(key :: BundleKey, body :: String) -> RouteBundle!String do
  Ok((compile_bundle(key, body)?).routes)
end

## Known releases require an exact version from pinned release and ancestry data.
pub fn select_parser(bundle :: PublishedMatcher, template_id :: Int,
  release :: ReleaseSelection) -> PublishedParser!String do
  if !Map.has_key(bundle.templates, template_id) do
    return Err("template is absent from the published bundle")
  end
  let versions = Map.get(bundle.templates, template_id).versions
  case release do
    KnownReleaseVersion(version) ->
      if !Map.has_key(versions, version) do
        return Err("release's parser version is absent from the published bundle")
      end
      Ok(Map.get(versions, version))
    UnknownRelease ->
      let newest = List.reduce(Map.to_list(versions), None, fn(best, entry) do
        let (_, parser) = entry
        case best do
          Some(prior) when prior.version >= parser.version -> best
          _ when parser.status == "active" -> Some(parser)
          _ -> best
        end
      end)
      Option.ok_or(newest, "no active parser for an unknown release")
    UnresolvedRelease -> Err("release has no unambiguous pinned parser version")
  end
end
