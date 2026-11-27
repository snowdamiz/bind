from RankingQuery import read_query_value
from CandidatePayload import CandidateQuery, item_spec
from DashboardAdmission import ExecutionHealth
from DashboardRanking import publish_minimum, suggest_minimum
from PatchEvidence import CandidateAdmission, ItemFields, PatchEvidence
from PatchSnapshot import agent_ownership, children, put_member, remove_member, same_value, value_text
from PatchTypes import (
  CandidateOption, PatchText, PlannerCandidate, ScalarBinding, SizePreset, option_wire
)
from RankIdentity import ItemIdentity, candidate_key, key_string, visible_identity
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub type ContentError do
  MissingAdmission
  UnhealthyQuery
  LowScore
  InvalidContent(String)
end

pub struct AdmittedContent do
  spec :: JsonValue
  admission :: CandidateAdmission
  score :: Float
end

pub fn item_fields(admission :: CandidateAdmission) -> ItemFields do
  ItemFields { fields: admission.fields, group_fields: admission.group_fields }
end

pub fn fields_for_current(evidence :: PatchEvidence, item :: JsonValue) -> ItemFields do
  let row = List.find(evidence.current, fn row -> row.item == value_text(item, "id") end)
  case row do
    Some(found) ->
      case parse_json_value(Json.encode(found.query)) do
        Ok(query) when same_value(query, read_query_value(item, "query")) ->
          ItemFields { fields: found.fields, group_fields: found.group_fields }
        _ -> ItemFields { fields: [], group_fields: [] }
      end
    None -> ItemFields { fields: [], group_fields: [] }
  end
end

pub fn stable_id(prefix :: String, scope :: List<String>) -> String do
  let encoded = Json.encode(json { scope: scope })
  prefix <> Crypto.sha256_hex(Bytes.from_utf8(encoded))
end

fn authorized_query(evidence :: PatchEvidence, candidate :: PlannerCandidate,
  query :: JsonValue) -> CandidateAdmission!ContentError do
  let key = candidate_key(candidate.ranked.candidate)
  let matched = List.filter(evidence.candidates, fn row ->
    row.key == key && row.primitive == candidate.primitive
      && case parse_json_value(Json.encode(row.query)) do
        Ok(value) -> same_value(value, query)
        Err(_) -> false
      end
  end)
  case matched do
    [row] when row.health == ExecutionHealth.Healthy -> Ok(row)
    [_] -> Err(ContentError.UnhealthyQuery)
    _ -> Err(ContentError.MissingAdmission)
  end
end

pub fn apply_copy(item :: JsonValue, copy :: PatchText) -> JsonValue do
  let titled = put_member(item, "title", JsonString(copy.title))
  case copy.description do
    Some(description) when description != "" -> put_member(titled, "description", JsonString(description))
    Some(_) -> remove_member(titled, "description")
    None -> titled
  end
end

fn dimensions(primitive :: String, size :: SizePreset) -> (Int, Int) do
  case (primitive, size) do
    ("metric_tile", Small) -> (3, 2)
    ("metric_tile", Medium) -> (4, 2)
    ("metric_tile", Large) -> (6, 2)
    ("metric_tile", Wide) -> (12, 2)
    ("table", Small) | ("entity_list", Small) | ("log_stream", Small) -> (6, 4)
    ("table", Medium) | ("entity_list", Medium) | ("log_stream", Medium) -> (8, 4)
    ("table", Large) | ("entity_list", Large) | ("log_stream", Large) -> (8, 5)
    ("table", Wide) | ("entity_list", Wide) | ("log_stream", Wide) -> (12, 5)
    (_, Small) -> (4, 3)
    (_, Medium) -> (6, 4)
    (_, Large) -> (8, 4)
    (_, Wide) -> (12, 4)
  end
end

pub fn materialize(evidence :: PatchEvidence, candidate :: PlannerCandidate,
  id :: String, run :: String, copy :: PatchText, size :: SizePreset) -> AdmittedContent!ContentError do
  let view = Option.ok_or(List.find(candidate.ranked.presentations,
    fn view -> view.identity.primitive == candidate.primitive end), ContentError.MissingAdmission)?
  if view.score < suggest_minimum() do return Err(ContentError.LowScore) end
  let draft = Option.ok_or(item_spec(candidate.ranked.candidate, candidate.primitive, id, run), ContentError.MissingAdmission)?
  let spec = case parse_json_value(Json.encode(draft)) do
    Ok(value) -> value
    Err(reason) -> return Err(ContentError.InvalidContent(reason))
  end
  let admitted = authorized_query(evidence, candidate, read_query_value(spec, "query"))?
  let (w, h) = dimensions(candidate.primitive, size)
  let layout = JsonObject([("w", JsonNumber("#{w}")), ("h", JsonNumber("#{h}"))])
  Ok(AdmittedContent { spec: put_member(apply_copy(spec, copy), "layout", layout),
    admission: admitted, score: view.score })
end

pub fn can_publish(content :: AdmittedContent) -> Bool = content.score >= publish_minimum()

pub fn note_spec(evidence :: PatchEvidence, id :: String, run :: String, body :: String,
  bindings :: List<ScalarBinding>) -> JsonValue!ContentError do
  let entries = for binding in bindings do
    let candidate = binding.candidate
    let raw = case candidate.ranked.candidate.query do
      CandidateQuery.Executable(query) -> query
      CandidateQuery.RequiresCompiler(query, _) -> query
      _ -> return Err(ContentError.MissingAdmission)
    end
    let query = case parse_json_value(Json.encode(raw)) do
      Ok(value) -> value
      Err(reason) -> return Err(ContentError.InvalidContent(reason))
    end
    authorized_query(evidence, candidate, query)?
    let names = List.map(children(query, "measures"), fn measure -> value_text(measure, "name") end)
    if value_text(query, "kind") != "scalar" || names != [binding.measure] do
      return Err(ContentError.InvalidContent("note binding must select the admitted scalar measure"))
    end
    (binding.name, JsonObject([("query", query), ("measure", JsonString(binding.measure))]))
  end
  let config = JsonObject([("text", JsonString(body)), ("bindings", JsonObject(entries))])
  let layout = JsonObject([("w", JsonNumber("12")), ("h", JsonNumber("3"))])
  let provenance = JsonObject([("created_by", JsonString("dashboard-agent")), ("run", JsonString(run)),
    ("reason", JsonString("Explains the metrics on this page."))])
  Ok(JsonObject([("spec_version", JsonNumber("1")), ("id", JsonString(id)), ("primitive", JsonString("note")),
    ("title", JsonString("Overview note")), ("config", config), ("layout", layout),
    ("ownership", agent_ownership()), ("provenance", provenance)]))
end

pub fn patch_item_identity(evidence :: PatchEvidence, spec :: JsonValue) -> ItemIdentity!String do
  let query = case read_query_value(spec, "query") do
    JsonNull -> None
    value -> Some(Json.parse(encode_json_value(value)?)?)
  end
  let archetype = case value_text(read_query_value(spec, "provenance"), "archetype") do
    "" -> None
    id -> Some(id)
  end
  visible_identity(query, None, archetype, value_text(spec, "primitive"), evidence.events)
end

pub fn changed_paths(old :: JsonValue, updated :: JsonValue, paths :: List<String>) -> List<String> do
  List.filter(paths, fn path -> !same_value(read_query_value(old, path), read_query_value(updated, path)) end)
end

pub fn option_path(choice :: CandidateOption) -> String do
  case choice do
    BreakdownField(_) -> "query.group_by"
    RangeChoice(_) -> "query.time"
    Comparison(_) -> "query.time.compare"
    StyleChoice(_) -> "config.style"
  end
end

pub fn option_draft(item :: JsonValue, choice :: CandidateOption) -> JsonValue!String do
  let (_, encoded) = option_wire(choice)
  let value = parse_json_value(encoded)?
  let query = read_query_value(item, "query")
  let time = read_query_value(query, "time")
  case choice do
    StyleChoice(_) ->
      Ok(put_member(item, "config", put_member(read_query_value(item, "config"), "style", value)))
    BreakdownField(_) ->
      if List.length(children(query, "group_by")) != 1 do
        return Err("breakdown edit requires a single existing grouping dimension")
      end
      Ok(put_member(item, "query", put_member(query, "group_by", JsonArray([value]))))
    RangeChoice(_) ->
      let relative = List.reduce(["from", "until", "from_ns", "until_ns"], time, remove_member)
      Ok(put_member(item, "query", put_member(query, "time", put_member(relative, "range", value))))
    Comparison(enabled) ->
      let compared = if enabled do put_member(time, "compare", JsonString("previous_period"))
        else remove_member(time, "compare") end
      Ok(put_member(item, "query", put_member(query, "time", compared)))
  end
end
