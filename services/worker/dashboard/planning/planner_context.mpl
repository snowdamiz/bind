from CandidatePayload import CandidateQuery, Presentation
from DashboardRanking import RankedCandidate
from PatchTypes import (
  CandidateOffer, CandidateOption, CurrentItemSpec, CurrentPageSpec, CurrentSectionSpec,
  ItemEvidence, PatchText, PlannerCandidate, PlannerContext, PlannerInput, group_fields
)
from RankIdentity import candidate_key, key_string
from RankingQuery import array_items, member, query_members, ranking_value_text, read_query_value, source_events
from RecordJson import JsonValue

pub fn current_sections(pages :: List<CurrentPageSpec>) -> List<CurrentSectionSpec> do
  List.flat_map(pages, fn page -> page.sections end)
end

pub fn current_items(pages :: List<CurrentPageSpec>) -> List<CurrentItemSpec> do
  List.flat_map(current_sections(pages), fn section -> section.items end)
end

fn valid_ids(ids :: List<String>) -> Bool do
  List.all(ids, fn id -> id != "" end) && Set.size(Set.from_list(ids)) == List.length(ids)
end

fn valid_field_ids(ids :: List<String>) -> Bool do
  valid_ids(ids) && List.all(ids, fn id -> Regex.is_match(~r/\Afld_[0-9A-Za-z]{4,64}\z/, id) end)
end

fn groupable(kind :: String) -> Bool do
  List.contains(["series", "breakdown", "funnel"], kind)
end

fn valid_item_evidence(item :: CurrentItemSpec) -> Bool do
  let fields = group_fields(item.evidence.options)
  valid_field_ids(item.evidence.fields)
    && !(item.note && item.evidence.groupable)
    && (List.length(fields) == 0 || item.evidence.groupable)
    && List.all(fields, fn id -> List.contains(item.evidence.fields, id) end)
end

fn copy_tokens(value :: JsonValue) -> List<String> do
  case value do
    JsonString(token) -> [token]
    JsonNumber(token) -> [token]
    JsonArray(values) -> List.flatten(for entry in values do copy_tokens(entry) end)
    _ -> []
  end
end

fn numeric_copy_tokens(query :: List<(String, JsonValue)>, config :: List<(String, JsonValue)>) -> List<String> do
  let time = member(query, "time")
  let measures = array_items(member(query, "measures"))
  let numeric = ["limit", "buckets", "percentiles", "window", "periods"]
  let specs = List.flat_map(numeric, fn key -> copy_tokens(member(query, key)) ++ copy_tokens(member(config, key)) end)
  specs ++ copy_tokens(read_query_value(time, "range")) ++ copy_tokens(read_query_value(time, "interval"))
    ++ List.flat_map(measures, fn measure -> copy_tokens(read_query_value(measure, "name")) ++ copy_tokens(read_query_value(measure, "agg")) end)
end

fn valid_caller_option(option :: CandidateOption, kind :: String, primitive :: String,
  query :: List<(String, JsonValue)>, fields :: List<String>) -> Bool do
  case option do
    BreakdownField(id) ->
      List.contains(fields, id) && List.contains(["timeseries", "bar", "table", "heatmap", "funnel"], primitive)
        && groupable(kind)
    RangeChoice(_) -> Option.is_some(ranking_value_text(read_query_value(member(query, "time"), "range")))
    Comparison(_) -> List.contains(["scalar", "series", "breakdown"], kind)
    StyleChoice(_) -> primitive == "timeseries"
  end
end

fn scalar_measure(kind :: String, query :: List<(String, JsonValue)>) -> Option<String> do
  if kind != "scalar" do return None end
  case array_items(member(query, "measures")) do
    [measure] ->
      case ranking_value_text(read_query_value(measure, "name")) do
        Some(name) when Regex.is_match(~r/\A[a-z][a-z0-9_]{0,63}\z/, name) -> Some(name)
        _ -> None
      end
    _ -> None
  end
end

fn ranked_presentation(row :: RankedCandidate) -> Presentation!String do
  case row.presentations do
    [] -> Err("ranked candidate has no eligible presentation")
    first :: _ ->
      Option.ok_or(List.find(row.candidate.presentations,
        fn view -> view.primitive == first.identity.primitive && Option.is_none(view.dependency) end),
        "ranked presentation is missing from its candidate")
  end
end

fn assign(row :: RankedCandidate, offer :: Option<CandidateOffer>, index :: Int) -> PlannerCandidate!String do
  let query = case row.candidate.query do
    CandidateQuery.Executable(ir) -> query_members(ir)?
    _ -> return Err("planner candidate must be executable")
  end
  let kind = Option.ok_or(ranking_value_text(member(query, "kind")), "missing candidate query kind")?
  let view = ranked_presentation(row)?
  let config = query_members(view.config)?
  let (fields, options) = case offer do
    Some(bound) -> (bound.fields, bound.options)
    None -> ([], [])
  end
  if !valid_field_ids(fields)
    || (List.length(fields) > 0 && List.length(source_events(member(query, "source"))) == 0)
    || !List.all(options, fn option -> valid_caller_option(option, kind, view.primitive, query, fields) end) do
    return Err("planner candidate has incompatible option evidence")
  end
  let id = if index < 10 do "c0#{index}" else "c#{index}" end
  let defaults = PatchText { title: row.candidate.title, description: Some(row.candidate.reason) }
  let evidence = ItemEvidence { groupable: groupable(kind), fields: fields, options: options, fallback: defaults,
    text_tokens: numeric_copy_tokens(query, config) }
  Ok(PlannerCandidate { id: id, ranked: row, primitive: view.primitive, evidence: evidence,
    scalar_measure: scalar_measure(kind, query) })
end

## Use the same scoped inputs and resulting context for the model schema and raw reply.
pub fn prepare_planner(input :: PlannerInput) -> PlannerContext!String do
  let pages = List.map(input.pages, fn page -> page.id end)
  let sections = List.map(current_sections(input.pages), fn section -> section.id end)
  let items = current_items(input.pages)
  let ids = pages ++ sections ++ List.map(items, fn item -> item.id end)
  let ranked_keys = List.map(input.ranked, fn row -> row.candidate.key end)
  let offer_keys = List.map(input.offers, fn offer -> key_string(offer.key) end)
  if input.run == "" || input.base_revision == Some("") || (input.base_revision == None && List.length(ids) != 0)
    || List.length(input.ranked) > 40 || !valid_ids(ids) || !valid_ids(ranked_keys) || !valid_ids(offer_keys)
    || !List.all(items, valid_item_evidence) || !List.all(offer_keys, fn key -> List.contains(ranked_keys, key) end)
    || !valid_ids(input.scope.env) || !valid_ids(input.scope.services) || !valid_ids(input.scope.release) do
    return Err("invalid planner run, layout, or candidate evidence")
  end
  let candidates = for (index, row) in List.enumerate(input.ranked) do
    let key = candidate_key(row.candidate)
    assign(row, List.find(input.offers, fn offer -> offer.key == key end), index + 1)?
  end
  let occupied = Set.from_list(ids)
  let new_pages = for n in Range.to_list(1..9) when !Set.contains(occupied, "p#{n}") do "p#{n}" end
  let new_sections = for n in Range.to_list(1..33) when !Set.contains(occupied, "s#{n}") do "s#{n}" end
  Ok(PlannerContext { run: input.run, base_revision: input.base_revision, candidates: candidates,
    pages: input.pages, new_pages: new_pages, new_sections: new_sections, scope: input.scope })
end
