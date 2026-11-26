from LoadPlan import Projection
from Parser import MatchResult, run_record
from ParserRuntime.Transform import FieldResult, FieldValue, ParserContext
from ProjectMatcher import PinnedMatcher
from PublishedMatcher import StorageField
from RawLog import log_dimensions, raw_log_content
from Record import RawRecord
from RecordJson import JsonValue, encode_json_value
from Resolve import RouteBundle

pub type HostedProjection do
  HostedMatch(Projection)
  HostedMiss
  RequiresStage3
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

fn event_fields(bindings :: List<StorageField>,
  results :: List<(String, FieldResult)>) -> List<(String, JsonValue)>!String do
  if List.length(bindings) != List.length(results) do
    return Err("parser result does not cover the published fields")
  end
  let fields = for (binding, (_, result)) in List.zip(bindings, results) do
    case result do
      Parsed(value) ->
        if binding.slot == "extra" do
          ([], [(binding.field_id, JsonString(extra_value(value)?))])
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
pub fn project_hosted_defaults(bundle :: PinnedMatcher,
  pinned_snapshot :: Int,
  template_storage_id :: Int,
  version :: Int,
  record :: RawRecord,
  context :: ParserContext) -> HostedProjection!String do
  if bundle.routes.project_id != record.project_id || bundle.routes.as_of_snapshot != pinned_snapshot do
    return Err("registry bundle differs from the pinned projection scope")
  end
  if Option.is_some(record.edge) do
    return Err("edge record requires a separate projection route")
  end
  let publication = Option.ok_or(bundle.published, "pinned matcher has no published parsers")?
  if publication.routes.project_id != record.project_id do
    return Err("registry bundle differs from the pinned projection scope")
  end
  if !Map.has_key(publication.templates, template_storage_id) do
    return Err("selected parser is absent from the pinned bundle")
  end
  let template = Map.get(publication.templates, template_storage_id)
  if !Map.has_key(template.versions, version) do
    return Err("selected parser is absent from the pinned bundle")
  end
  let parser = Map.get(template.versions, version)
  if parser.has_protected_fields do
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
        ("event_id", JsonNumber(Int.to_string(template.event_type_storage_id))),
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
