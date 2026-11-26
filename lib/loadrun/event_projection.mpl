from LoadPlan import Projection
from Parser import MatchResult, ParserSpec, compile_spec, run_record
from ParserRuntime.Transform import FieldResult, FieldValue, ParserContext
from ParserRuntime.Value import array_property, optional_string, property, string, string_property
from RawLog import log_dimensions, raw_log_content
from Record import RawRecord
from RecordJson import JsonValue, encode_json_value, parse_json_value

struct FieldBinding do
  id :: String
  name :: String
  slot :: String
  protected :: Bool
end

struct PublishedParser do
  event_id :: Int
  spec :: ParserSpec
  fields :: List<FieldBinding>
  requires_stage3 :: Bool
  requires_hash_keys :: Bool
end

pub struct ProjectionBundle do
  project_id :: Int
  as_of_snapshot :: Int
  parsers :: Map<(Int, Int), PublishedParser>
end

pub type HostedProjection do
  HostedMatch(Projection)
  HostedMiss
  RequiresStage3
end

fn unique_object(value :: JsonValue) -> Unit!String do
  case value do
    JsonObject(entries) ->
      let names = List.map(entries, fn entry -> Tuple.first(entry) end)
      if Set.size(Set.from_list(names)) != List.length(names) do
        return Err("duplicate member in registry projection metadata")
      end
      Ok(())
    _ -> Err("expected registry projection object")
  end
end

fn parser_version(value :: JsonValue, key :: String) -> Int!String do
  case property(value, key) do
    Some(JsonNumber(text)) ->
      let version = Option.ok_or(String.to_int(text), "invalid published parser version")?
      if version < 1 || version > 4294967295 || Int.to_string(version) != text do
        return Err("invalid published parser version")
      end
      Ok(version)
    _ -> Err("invalid published parser version")
  end
end

fn storage_id(value :: JsonValue, key :: String) -> Int!String do
  let text = string_property(value, key)?
  let id = Option.ok_or(String.to_int(text), "invalid registry storage ID")?
  if id <= 0 || Int.to_string(id) != text do
    return Err("invalid registry storage ID")
  end
  Ok(id)
end

fn valid_slot(slot :: String, kind :: String) -> Bool do
  if slot == "extra" do
    return true
  end
  if slot == "actor" || slot == "account" do
    return kind == "string"
  end
  let (prefix, limit) = case kind do
    "string" -> ("s", 24)
    "enum" -> ("s", 24)
    "int" -> ("i", 12)
    "float" -> ("f", 12)
    "bool" -> ("b", 4)
    "timestamp" -> ("t", 4)
    _ -> return false
  end
  if String.length(slot) != 3 || !String.starts_with(slot, prefix) do
    return false
  end
  let digits = String.slice(slot, 1, 3)
  let index = Option.unwrap_or(String.to_int(digits), 0)
  let padded = "0" <> Int.to_string(index)
  index >= 1 && index <= limit
    && digits == String.slice(padded, String.length(padded) - 2, String.length(padded))
end

fn valid_pii(pii :: String) -> Bool do
  List.contains(["none", "pseudonymous_id", "email", "phone", "ip", "name", "address", "secret", "free_text"], pii)
end

fn bind_field(spec :: JsonValue, meta :: JsonValue) -> FieldBinding!String do
  unique_object(spec)?
  unique_object(meta)?
  let id = string_property(meta, "field_id")?
  let kind = string_property(meta, "type")?
  let slot = string_property(meta, "slot")?
  let pii = string_property(meta, "pii")?
  let spec_pii = optional_string(spec, "pii", "none")?
  if id == "" || id != (string_property(spec, "id")?) || kind != (string_property(spec, "type")?) do
    return Err("published field ID or type differs from its spec")
  end
  if !valid_slot(slot, kind) || !valid_pii(pii) || !valid_pii(spec_pii) do
    return Err("invalid published field slot or PII class")
  end
  Ok(FieldBinding {
    id: id,
    name: string_property(spec, "name")?,
    slot: slot,
    protected: pii != "none"
  })
end

fn uses_hash(field :: JsonValue) -> Bool do
  case property(field, "transforms") do
    Some(JsonArray(ops)) ->
      List.any(ops, fn op -> property(op, "op") == Some(JsonString("hash")) end)
    _ -> false
  end
end

fn bind_parser(source :: JsonValue, meta :: JsonValue) -> ((Int, Int), PublishedParser)!String do
  let spec = parse_json_value(string(source)?)?
  unique_object(spec)?
  unique_object(meta)?
  let template = string_property(meta, "template_id")?
  let event_type = string_property(meta, "event_type_id")?
  let version = parser_version(meta, "parser_version")?
  if template == "" || event_type == "" || template != (string_property(spec, "template")?)
    || version != (parser_version(spec, "version")?) do
    return Err("published parser identity differs from its spec")
  end
  let specs = array_property(spec, "fields")?
  let metadata = array_property(meta, "fields")?
  if List.length(specs) != List.length(metadata) do
    return Err("published field metadata does not cover the spec")
  end
  let fields = for (entry, field) in List.zip(specs, metadata) do
    bind_field(entry, field)?
  end
  let ids = List.map(fields, fn field -> field.id end)
  let slots = List.flat_map(fields, fn field ->
    if field.slot == "extra" do [] else [field.slot] end
  end)
  if Set.size(Set.from_list(ids)) != List.length(ids) || Set.size(Set.from_list(slots)) != List.length(slots) do
    return Err("published parser repeats a field ID or a typed slot")
  end
  let template_id = storage_id(meta, "template_storage_id")?
  let event_id = storage_id(meta, "event_type_storage_id")?
  Ok(((template_id, version), PublishedParser {
    spec: compile_spec(spec)?,
    event_id: event_id,
    fields: fields,
    requires_stage3: List.any(fields, fn field -> field.protected end),
    requires_hash_keys: List.any(specs, uses_hash)
  }))
end

pub fn bind_projection_bundle(project_id :: Int,
  as_of_snapshot :: Int,
  body :: String) -> ProjectionBundle!String do
  if project_id < 1 || project_id > 4294967295 || as_of_snapshot < 1 do
    return Err("invalid registry projection scope")
  end
  let bundle = parse_json_value(body)?
  unique_object(bundle)?
  let storage = Option.ok_or(property(bundle, "storage"), "registry bundle is missing storage metadata")?
  unique_object(storage)?
  case property(storage, "version") do
    Some(JsonNumber("1")) -> ()
    _ -> return Err("unsupported registry storage version")
  end
  let specs = array_property(bundle, "specs")?
  let metadata = array_property(storage, "parsers")?
  if List.length(specs) != List.length(metadata) do
    return Err("published parser metadata does not cover the bundle")
  end
  let entries = for (spec, parser) in List.zip(specs, metadata) do
    bind_parser(spec, parser)?
  end
  let parsers = Map.from_list(entries)
  if Map.size(parsers) != List.length(entries) do
    return Err("registry bundle repeats a template storage ID and parser version")
  end
  Ok(ProjectionBundle { project_id: project_id, as_of_snapshot: as_of_snapshot, parsers: parsers })
end

fn slot_value(value :: FieldValue) -> Option<JsonValue>!String do
  case value do
    StringValue(text) -> Ok(Some(JsonString(text)))
    EnumValue(text) -> Ok(Some(JsonString(text)))
    IntValue(number) -> Ok(Some(JsonNumber(Int.to_string(number))))
    FloatValue(number) -> Ok(Some(JsonNumber(Float.to_string(number))))
    BoolValue(flag) -> Ok(Some(JsonBool(flag)))
    TimestampValue(ms) ->
      # DateTime64(3) covers [1900-01-01, 2300-01-01) UTC.
      if ms < -2208988800000 || ms >= 10413792000000 do
        return Ok(None)
      end
      let date = DateTime.from_unix_ms(ms)?
      let iso = DateTime.to_iso8601(date)
      Ok(Some(JsonString(String.slice(iso, 0, 10) <> " " <> String.slice(iso, 11, 23))))
    JsonField(_) -> Err("JSON field has a typed ClickHouse slot")
  end
end

fn extra_value(value :: FieldValue) -> String!String do
  case value do
    StringValue(text) -> Ok(text)
    EnumValue(text) -> Ok(text)
    IntValue(number) -> Ok(Int.to_string(number))
    FloatValue(number) -> Ok(Float.to_string(number))
    BoolValue(flag) -> Ok(Json.encode_bool(flag))
    TimestampValue(ms) -> Ok(Int.to_string(ms))
    JsonField(raw) -> encode_json_value(raw)
  end
end

fn event_fields(bindings :: List<FieldBinding>,
  results :: List<(String, FieldResult)>) -> List<(String, JsonValue)>!String do
  if List.length(bindings) != List.length(results) do
    return Err("parser result does not cover the published fields")
  end
  let fields = for (binding, (name, result)) in List.zip(bindings, results) do
    if name != binding.name do
      return Err("parser result differs from the published field order")
    end
    case result do
      Parsed(value) ->
        if binding.slot == "extra" do
          ([], [(binding.id, JsonString(extra_value(value)?))])
        else
          case slot_value(value)? do
            Some(column) -> ([(binding.slot, column)], [])
            None -> ([], [])
          end
        end
      _ -> ([], [])
    end
  end
  let slots = List.flat_map(fields, fn field -> Tuple.first(field) end)
  let extra = List.flat_map(fields, fn field -> Tuple.second(field) end)
  Ok(slots ++ [("extra", JsonObject(extra))])
end

## For hosted routes under the project's default field policy. A protected or
## edge route requires its own policy-aware projection before any row can leave.
pub fn project_hosted_defaults(bundle :: ProjectionBundle,
  pinned_snapshot :: Int,
  template_storage_id :: Int,
  version :: Int,
  record :: RawRecord,
  context :: ParserContext) -> HostedProjection!String do
  if bundle.project_id != record.project_id || bundle.as_of_snapshot != pinned_snapshot do
    return Err("registry bundle differs from the pinned projection scope")
  end
  if Option.is_some(record.edge) do
    return Err("edge record requires a separate projection route")
  end
  let key = (template_storage_id, version)
  if !Map.has_key(bundle.parsers, key) do
    return Err("selected parser is absent from the pinned bundle")
  end
  let parser = Map.get(bundle.parsers, key)
  if parser.requires_stage3 do
    return Ok(RequiresStage3)
  end
  if parser.requires_hash_keys do
    case context.hash_keys do
      Some((edge, server)) when Bytes.length(edge) > 0 && Bytes.length(server) > 0 -> ()
      _ -> return Err("published parser requires project hash keys")
    end
  end
  case run_record(parser.spec, record, context) do
    NoMatch -> Ok(HostedMiss)
    Matched(results) ->
      let ids = [
        ("template_id", JsonNumber(Int.to_string(template_storage_id))),
        ("event_id", JsonNumber(Int.to_string(parser.event_id))),
        ("parser_version", JsonNumber(Int.to_string(version)))
      ]
      let common = ids ++ log_dimensions(record)?
      let content = raw_log_content(record)?
      let log = encode_json_value(JsonObject(common ++ content))?
      let fields = event_fields(parser.fields, results)?
      let event = encode_json_value(JsonObject(common ++ [("edge", JsonNumber("0"))] ++ fields))?
      Ok(HostedMatch(Projected(log, Some(event))))
  end
end
