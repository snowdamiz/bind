from DashboardAdmission import AdmissionBudget, default_budget
from DashboardRanking import RankedCandidate
from CandidatePayload import Candidate
from DashboardRetirement import FieldStatus, ItemOrigin, RetirementReason, retirement_reason
from DashboardRuns import DashboardChangeBudget
from DashboardShape import create_dashboard_shape_check
from PatchContent import (
  ContentError, apply_copy, can_publish, changed_paths, fields_for_current, patch_item_identity,
  item_fields, materialize, note_spec, option_draft, option_path, stable_id
)
from PatchControls import prepare_filter_bar
from PatchEvidence import ItemFields, PatchBase, PatchEvidence
from PatchSnapshot import (
  PatchLayout, PatchPlacement, PatchSection, agent_ownership, append_item, by_id, children, find_item,
  find_section, id_of, item_protected, ownership, page_items, page_protected,
  put_member, read_layout, refs, remove_member, replace_node, same_value, section_protected, sections,
  update_section, value_text
)
from PatchTypes import (
  CandidateOption, ItemRef, PageIcon, PageRef, PatchOperation, PatchRetirementReason, PatchText,
  PlannerCandidate, PlannerControl, PlannerResponse, ScalarBinding, SectionRef, SizePreset, TextTarget,
  max_operations, page_icons
)
from RankIdentity import CandidateKey, candidate_key, duplicates, key_string
from RankingQuery import ranking_value_text, read_query_value
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub type SuggestionReason do
  ProtectedPath
  ChangeBudget
  ClutterLimit
  MoveRequiresAcceptance
  BelowPublicationScore
  ExistingOptionNeedsAcceptance
  ExistingFilterBarNeedsAcceptance
  PageOrderNeedsAcceptance
  Autonomy
end deriving(Eq)

pub type DropReason do
  PlannerRejected(String)
  UnknownReference
  ReusedReference
  InvalidAnchor
  CandidateRejected(ContentError)
  DuplicateItem
  NoChange
  EmptyContainer
  InvalidShape(String)
  IneligibleRetirement
  UnresolvedRetirement(PatchRetirementReason)
  UnprovenRepair
  MissingOptionOffer
  InvalidControls(String)
  DependentReference
  SuppressedRename
  ExcludedFromBlankLayout(SuggestionReason)
end

pub struct ProposedPatch do
  index :: Int
  operation :: PatchOperation
end

pub struct AppliedPatch do
  patch :: ProposedPatch
  page :: String
  section :: Option<String>
  item :: Option<String>
  candidate :: Option<CandidateKey>
end

## Patch indices refer to the original plan. Each bundle carries its proposed headings.
## Automatic publication rewrites surviving local refs to their committed IDs.
pub struct PatchSuggestion do
  reason :: SuggestionReason
  patches :: List<ProposedPatch>
end

pub struct PatchDrop do
  index :: Int
  reason :: DropReason
end

pub struct PatchAssembly do
  snapshot :: String
  changes :: List<AppliedPatch>
  suggestions :: List<PatchSuggestion>
  dropped :: List<PatchDrop>
end

type Decision do
  Drop(DropReason)
  Suggest(SuggestionReason, List<ProposedPatch>)
end

struct Context do
  base :: PatchBase
  original :: PatchLayout
  evidence :: PatchEvidence
  budget :: DashboardChangeBudget
  limits :: AdmissionBudget
  provenance_run :: String
  shape :: Fun(List<JsonValue>) -> Unit!String
end

struct State do
  layout :: PatchLayout
  page_refs :: Map<String, String>
  section_refs :: Map<String, String>
  blocked_pages :: Set<String>
  admitted :: Map<String, ItemFields>
  changes :: List<AppliedPatch>
  suggestions :: List<PatchSuggestion>
  dropped :: List<PatchDrop>
  adds :: Int
  retires :: Int
  renames :: Int
end

fn require<T>(value :: Option<T>) -> T!Decision = Option.ok_or(value, Decision.Drop(UnknownReference))

fn checked(ctx :: Context, item :: JsonValue) -> Unit!Decision do
  case ctx.shape([remove_member(item, "validation")]) do
    Ok(_) -> Ok(())
    Err(reason) -> Err(Decision.Drop(DropReason.InvalidShape(reason)))
  end
end

fn defer(reason :: SuggestionReason) -> Decision = Decision.Suggest(reason, [])

fn record(state :: State, patch :: ProposedPatch, page :: String, section :: Option<String>,
  item :: Option<String>, candidate :: Option<CandidateKey>) -> State do
  let change = AppliedPatch { patch: patch, page: page, section: section, item: item, candidate: candidate }
  %{state | changes: [change] ++ state.changes}
end

fn dependencies(state :: State, page :: String, section :: Option<String>) -> List<ProposedPatch> do
  let selected = List.filter(state.changes, fn change ->
    case change.patch.operation do
      AddPage(_, _, _, _) -> change.page == page
      AddSection(_, _, _, _) -> change.page == page && change.section == section
      _ -> false
    end
  end)
  List.map(List.reverse(selected), fn change -> change.patch end)
end

fn page_at(ctx :: Context, state :: State, ref :: PageRef) -> JsonValue!Decision do
  let id = case ref do
    CurrentPage(id) -> require(by_id(ctx.original.pages, id))? |> id_of()
    AddedPage(alias) ->
      if !Map.has_key(state.page_refs, alias) do return Err(Decision.Drop(UnknownReference)) end
      Map.get(state.page_refs, alias)
  end
  require(by_id(state.layout.pages, id))
end

fn section_at(ctx :: Context, state :: State, ref :: SectionRef) -> PatchSection!Decision do
  case ref do
    CurrentSection(id) ->
      let original = require(find_section(ctx.original, id))?
      let page = require(by_id(state.layout.pages, id_of(original.page)))?
      let section = require(by_id(sections(page), id))?
      Ok(PatchSection { page: page, section: section })
    AddedSection(alias) ->
      if !Map.has_key(state.section_refs, alias) do return Err(Decision.Drop(UnknownReference)) end
      require(find_section(state.layout, Map.get(state.section_refs, alias)))
  end
end

fn item_at(ctx :: Context, state :: State, ref :: ItemRef) -> PatchPlacement!Decision do
  case ref do
    CurrentItem(id) ->
      require(by_id(ctx.original.items, id))?
      require(find_item(state.layout, id))
  end
end

fn new_id(ctx :: Context, prefix :: String, local :: List<String>) -> String do
  stable_id(prefix, ["#{ctx.base.project_id}", ctx.provenance_run] ++ local)
end

fn add_after(values :: List<JsonValue>, anchor :: String, node :: JsonValue) -> List<JsonValue> do
  if anchor == "" do return values ++ [node] end
  List.flat_map(values, fn existing -> if id_of(existing) == anchor do [existing, node] else [existing] end end)
end

fn order_of(page :: JsonValue, fallback :: Int) -> Int do
  case read_query_value(page, "order") do
    JsonNumber(token) -> Option.unwrap_or(String.to_int(token), fallback)
    _ -> fallback
  end
end

fn add_page(ctx :: Context, state :: State, patch :: ProposedPatch, ref :: PageRef, title :: String,
  icon :: PageIcon, anchor_ref :: Option<PageRef>) -> State!Decision do
  let alias = case ref do AddedPage(alias) -> alias; _ -> return Err(Decision.Drop(ReusedReference)) end
  let id = new_id(ctx, "pg_", [alias])
  if Map.has_key(state.page_refs, alias) || Option.is_some(by_id(state.layout.pages, id)) do
    return Err(Decision.Drop(ReusedReference))
  end
  let persisted = List.filter(state.layout.pages, fn page -> Option.is_some(by_id(ctx.original.pages, id_of(page))) end)
  let staged = List.filter(state.layout.pages, fn page -> Option.is_none(by_id(ctx.original.pages, id_of(page))) end)
  let (order, last) = List.reduce(List.enumerate(persisted), (-1, ""), fn((high, last), (index, page)) do
    let value = order_of(page, index)
    if value > high || (value == high && id_of(page) > last) do (value, id_of(page)) else (high, last) end
  end)
  let icon_name = List.head(List.map(List.filter(page_icons(), fn((_, value)) -> value == icon end),
    fn((key, _)) -> key end))
  let page = JsonObject([("id", JsonString(id)), ("title", JsonString(title)), ("icon", JsonString(icon_name)),
    ("filter_bar", JsonObject([("controls", JsonArray([]))])), ("sections", JsonArray([])),
    ("ownership", agent_ownership())])
  let (proposed, blocked) = case anchor_ref do
    None -> (staged ++ [page], false)
    Some(anchor) ->
      let resolved = id_of(page_at(ctx, state, anchor)?)
      case anchor do
        AddedPage(_) -> (add_after(staged, resolved, page), Set.contains(state.blocked_pages, resolved))
        CurrentPage(_) when resolved == last -> ([page] ++ staged, false)
        CurrentPage(_) -> (staged ++ [page], true)
      end
  end
  let overflowing = order > 9223372036854775807 - List.length(proposed)
  let staged_pages = if blocked || overflowing do
    staged ++ [page]
  else
    for (index, entry) in List.enumerate(proposed) do
      put_member(entry, "order", JsonNumber("#{order + 1 + index}"))
    end
  end
  let blocked_pages = if blocked || overflowing do Set.add(state.blocked_pages, id) else state.blocked_pages end
  let next = %{state | layout: %{state.layout | pages: persisted ++ staged_pages},
    page_refs: Map.put(state.page_refs, alias, id), blocked_pages: blocked_pages}
  Ok(record(next, patch, id, None, None, None))
end

fn add_section(ctx :: Context, state :: State, patch :: ProposedPatch, page_ref :: PageRef, ref :: SectionRef,
  title :: String, anchor_ref :: Option<SectionRef>) -> State!Decision do
  let page = page_at(ctx, state, page_ref)?
  let page_id = id_of(page)
  let alias = case ref do AddedSection(alias) -> alias; _ -> return Err(Decision.Drop(ReusedReference)) end
  let id = new_id(ctx, "sec_", [page_id, alias])
  if Map.has_key(state.section_refs, alias)
    || List.any(state.layout.pages, fn page -> Option.is_some(by_id(sections(page), id)) end) do
    return Err(Decision.Drop(ReusedReference))
  end
  let anchor = case anchor_ref do
    None -> ""
    Some(ref) ->
      let anchor = section_at(ctx, state, ref)?
      if id_of(anchor.page) != page_id do return Err(Decision.Drop(InvalidAnchor)) end
      id_of(anchor.section)
  end
  let section = JsonObject([("id", JsonString(id)), ("title", JsonString(title)), ("items", JsonArray([]))])
  let updated = put_member(page, "sections", JsonArray(add_after(sections(page), anchor, section)))
  let next = %{state | layout: %{state.layout | pages: replace_node(state.layout.pages, updated)},
    section_refs: Map.put(state.section_refs, alias, id)}
  Ok(record(next, patch, page_id, Some(id), None, None))
end

fn is_original_section(ctx :: Context, page :: String, section :: String) -> Bool do
  case by_id(ctx.original.pages, page) do
    Some(original) -> Option.is_some(by_id(sections(original), section))
    None -> false
  end
end

fn live_section(ctx :: Context, page :: String, section :: JsonValue) -> Bool do
  List.length(refs(section)) > 0 || is_original_section(ctx, page, id_of(section))
end

fn live_page(ctx :: Context, page :: JsonValue) -> Bool do
  Option.is_some(by_id(ctx.original.pages, id_of(page))) || List.any(sections(page), fn section -> List.length(refs(section)) > 0 end)
end

fn tiles_in(layout :: PatchLayout, section :: JsonValue) -> Int do
  let ids = refs(section)
  List.length(List.filter(layout.items, fn item ->
    value_text(item, "primitive") == "metric_tile" && List.contains(ids, id_of(item))
  end))
end

fn addition_limits(ctx :: Context, state :: State, location :: PatchSection, spec :: JsonValue) -> Unit!Decision do
  let page = location.page
  let page_id = id_of(page)
  let section = location.section
  let count = List.length(page_items(state.layout, page))
  let agents = List.length(List.filter(state.layout.items, fn item -> ownership(item, ItemOrigin.User).origin == ItemOrigin.Agent end))
  let live_pages = List.filter(state.layout.pages, fn page -> live_page(ctx, page) end)
  let new_pages = List.filter(live_pages, fn page -> Option.is_none(by_id(ctx.original.pages, id_of(page))) end)
  let section_count = List.length(List.filter(sections(page), fn section -> live_section(ctx, page_id, section) end))
  let limits = ctx.limits
  if count >= limits.items_per_page || agents >= limits.agent_items_per_dashboard
    || (!live_page(ctx, page) && List.length(live_pages) >= limits.pages_per_dashboard)
    || (!live_section(ctx, page_id, section) && section_count >= limits.sections_per_page)
    || (value_text(spec, "primitive") == "metric_tile" && tiles_in(state.layout, section) >= limits.tiles_per_section) do
    return Err(defer(ClutterLimit))
  end
  let (adds, pages) = case ctx.budget do
    AddAndEdit(adds, pages, _, _) -> (adds, pages)
    RepairOnly(_) -> (0, 0)
    Suggestions ->
      case ctx.base.revision do None -> (24, 4); Some(_) -> (limits.adds_this_run, limits.new_pages_this_run) end
  end
  let (max_adds, max_pages) = if Option.is_none(ctx.base.revision) do
    (Math.min(adds, 24), Math.min(pages, 4))
  else
    (adds, pages)
  end
  if state.adds >= max_adds || (!live_page(ctx, page) && List.length(new_pages) >= max_pages) do
    return Err(defer(ChangeBudget))
  end
  Ok(())
end

fn duplicate(ctx :: Context, layout :: PatchLayout, spec :: JsonValue, except :: String) -> Bool!Decision do
  let target = case patch_item_identity(ctx.evidence, spec) do
    Ok(value) -> value
    Err(reason) -> return Err(Decision.Drop(DropReason.InvalidShape(reason)))
  end
  for item in layout.items when id_of(item) != except do
    case patch_item_identity(ctx.evidence, item) do
      Ok(value) when duplicates(target, value) -> return Ok(true)
      Err(reason) -> return Err(Decision.Drop(DropReason.InvalidShape(reason)))
      _ -> ()
    end
  end
  Ok(false)
end

fn finish_add(ctx :: Context, state :: State, patch :: ProposedPatch, location :: PatchSection, spec :: JsonValue,
  fields :: ItemFields, candidate :: Option<CandidateKey>, publishable :: Bool) -> State!Decision do
  checked(ctx, spec)?
  let id = id_of(spec)
  let page = id_of(location.page)
  let section = id_of(location.section)
  if Option.is_some(by_id(state.layout.items, id)) || duplicate(ctx, state.layout, spec, "")? do
    return Err(Decision.Drop(DuplicateItem))
  end
  let prerequisites = dependencies(state, page, Some(section))
  if section_protected(location, ["items"])
    || (!is_original_section(ctx, page, section) && page_protected(location.page, ["sections"])) do
    return Err(Decision.Suggest(ProtectedPath, prerequisites))
  end
  if Set.contains(state.blocked_pages, page) do
    return Err(Decision.Suggest(PageOrderNeedsAcceptance, prerequisites))
  end
  if !publishable do return Err(Decision.Suggest(BelowPublicationScore, prerequisites)) end
  case addition_limits(ctx, state, location, spec) do
    Err(Decision.Suggest(reason, _)) -> return Err(Decision.Suggest(reason, prerequisites))
    Err(other) -> return Err(other)
    Ok(_) -> ()
  end
  let next = %{state | layout: append_item(state.layout, location, spec), adds: state.adds + 1,
    admitted: Map.put(state.admitted, id, fields)}
  Ok(record(next, patch, page, Some(section), Some(id), candidate))
end

fn content_result<T>(result :: T!ContentError) -> T!Decision do
  case result do Ok(value) -> Ok(value); Err(reason) -> Err(Decision.Drop(DropReason.CandidateRejected(reason))) end
end

fn add_item(ctx :: Context, state :: State, patch :: ProposedPatch, ref :: SectionRef, candidate :: PlannerCandidate,
  copy :: PatchText, size :: SizePreset) -> State!Decision do
  let location = section_at(ctx, state, ref)?
  let key = candidate_key(candidate.ranked.candidate)
  let id = new_id(ctx, "itm_", [id_of(location.section), key_string(key), candidate.primitive])
  let content = content_result(materialize(ctx.evidence, candidate, id, ctx.provenance_run, copy, size))?
  finish_add(ctx, state, patch, location, content.spec, item_fields(content.admission), Some(key), can_publish(content))
end

fn add_note(ctx :: Context, state :: State, patch :: ProposedPatch, ref :: SectionRef, text :: String,
  bindings :: List<ScalarBinding>) -> State!Decision do
  let location = section_at(ctx, state, ref)?
  let page = id_of(location.page)
  if List.any(page_items(state.layout, location.page), fn item -> value_text(item, "primitive") == "note" end) do
    return Err(Decision.Drop(DuplicateItem))
  end
  let spec = content_result(note_spec(ctx.evidence, new_id(ctx, "itm_", ["note", page]), ctx.provenance_run, text, bindings))?
  finish_add(ctx, state, patch, location, spec, ItemFields { fields: [], group_fields: [] }, None, true)
end

fn rename_permission(ctx :: Context, state :: State, id :: String, title :: String, existing :: Bool) -> Int!Decision do
  if List.contains(ctx.evidence.suppressed_renames, (id, title)) do return Err(Decision.Drop(SuppressedRename)) end
  if !existing do return Ok(state.renames) end
  case ctx.budget do
    AddAndEdit(_, _, _, limit) when state.renames < limit -> Ok(state.renames + 1)
    Suggestions -> Ok(state.renames + 1)
    _ -> Err(defer(ChangeBudget))
  end
end

fn set_text(ctx :: Context, state :: State, patch :: ProposedPatch, target :: TextTarget, copy :: PatchText) -> State!Decision do
  case target do
    PageTitle(ref) ->
      let page = page_at(ctx, state, ref)?
      let id = id_of(page)
      if value_text(page, "title") == copy.title do return Err(Decision.Drop(NoChange)) end
      if page_protected(page, ["title"]) do return Err(defer(ProtectedPath)) end
      let renames = rename_permission(ctx, state, id, copy.title, Option.is_some(by_id(ctx.original.pages, id)))?
      let update = put_member(page, "title", JsonString(copy.title))
      let next = %{state | layout: %{state.layout | pages: replace_node(state.layout.pages, update)}, renames: renames}
      Ok(record(next, patch, id, None, None, None))
    SectionTitle(ref) ->
      let location = section_at(ctx, state, ref)?
      let page = id_of(location.page)
      let id = id_of(location.section)
      if value_text(location.section, "title") == copy.title do return Err(Decision.Drop(NoChange)) end
      if section_protected(location, ["title"]) do return Err(defer(ProtectedPath)) end
      let renames = rename_permission(ctx, state, id, copy.title, is_original_section(ctx, page, id))?
      let update = put_member(location.section, "title", JsonString(copy.title))
      let next = %{state | layout: update_section(state.layout, location.page, update), renames: renames}
      Ok(record(next, patch, page, Some(id), None, None))
    ItemCopy(ref) ->
      let placed = item_at(ctx, state, ref)?
      let id = id_of(placed.item)
      let update = apply_copy(placed.item, copy)
      let paths = changed_paths(placed.item, update, ["title", "description"])
      if List.length(paths) == 0 do return Err(Decision.Drop(NoChange)) end
      if item_protected(placed, paths) do return Err(defer(ProtectedPath)) end
      checked(ctx, update)?
      let renames = rename_permission(ctx, state, id, copy.title, true)?
      let next = %{state | layout: %{state.layout | items: replace_node(state.layout.items, update)}, renames: renames}
      Ok(record(next, patch, id_of(placed.location.page), Some(id_of(placed.location.section)), Some(id), None))
  end
end

fn set_option(ctx :: Context, state :: State, ref :: ItemRef, choice :: CandidateOption) -> State!Decision do
  let placed = item_at(ctx, state, ref)?
  let item = placed.item
  let offer = List.find(ctx.evidence.current, fn row ->
    row.item == id_of(item) && List.contains(row.options, choice)
    && case parse_json_value(Json.encode(row.query)) do
      Ok(query) -> same_value(query, read_query_value(item, "query"))
      Err(_) -> false
    end
  end)
  if Option.is_none(offer) do return Err(Decision.Drop(MissingOptionOffer)) end
  let update = case option_draft(item, choice) do
    Ok(value) -> value
    Err(reason) -> return Err(Decision.Drop(DropReason.InvalidShape(reason)))
  end
  if same_value(item, update) do return Err(Decision.Drop(NoChange)) end
  if item_protected(placed, [option_path(choice)]) do return Err(defer(ProtectedPath)) end
  checked(ctx, update)?
  Err(defer(ExistingOptionNeedsAcceptance))
end

fn admitted_fields(ctx :: Context, state :: State, item :: JsonValue) -> ItemFields do
  let id = id_of(item)
  if Map.has_key(state.admitted, id) do Map.get(state.admitted, id) else fields_for_current(ctx.evidence, item) end
end

fn controls_of(page :: JsonValue) -> List<JsonValue> do
  children(read_query_value(page, "filter_bar"), "controls")
end

fn explicit_control_reference(page :: JsonValue, id :: String) -> Bool do
  List.any(controls_of(page), fn control -> List.any(children(control, "target_items"), fn value ->
    ranking_value_text(value) == Some(id)
  end) end)
end

fn replace_item(ctx :: Context, state :: State, patch :: ProposedPatch, ref :: ItemRef, candidate :: PlannerCandidate,
  copy :: PatchText) -> State!Decision do
  let placed = item_at(ctx, state, ref)?
  let item = placed.item
  let id = id_of(item)
  let page = placed.location.page
  let section = placed.location.section
  if !Map.has_key(ctx.evidence.retirements, id) do return Err(Decision.Drop(UnprovenRepair)) end
  if Map.has_key(state.admitted, id) do return Err(Decision.Drop(UnprovenRepair)) end
  case Map.get(ctx.evidence.retirements, id).fields do
    FieldStatus.RetiredFieldWithRepair -> ()
    _ -> return Err(Decision.Drop(UnprovenRepair))
  end
  let content = content_result(materialize(ctx.evidence, candidate, id, ctx.provenance_run, copy, SizePreset.Medium))?
  let with_layout = put_member(content.spec, "layout", read_query_value(item, "layout"))
  let with_owner = put_member(with_layout, "ownership", read_query_value(item, "ownership"))
  let update = case read_query_value(item, "link") do
    JsonNull -> with_owner
    page_target -> put_member(with_owner, "link", page_target)
  end
  let paths = changed_paths(item, update, ["spec_version", "title", "description", "primitive", "query",
    "config", "provenance", "validation"])
  if item_protected(placed, paths) do return Err(defer(ProtectedPath)) end
  if List.contains(paths, "title") && List.contains(ctx.evidence.suppressed_renames, (id, copy.title)) do
    return Err(Decision.Drop(SuppressedRename))
  end
  if !List.contains(paths, "query") do return Err(Decision.Drop(UnprovenRepair)) end
  checked(ctx, update)?
  if duplicate(ctx, state.layout, update, id)? do return Err(Decision.Drop(DuplicateItem)) end
  if explicit_control_reference(page, id) do return Err(Decision.Drop(DependentReference)) end
  if value_text(item, "primitive") != "metric_tile" && value_text(update, "primitive") == "metric_tile"
    && tiles_in(state.layout, section) >= ctx.limits.tiles_per_section do return Err(defer(ClutterLimit)) end
  if !can_publish(content) do return Err(defer(BelowPublicationScore)) end
  case ctx.budget do
    RepairOnly(items) when List.contains(items, id) -> ()
    Suggestions -> ()
    _ -> return Err(defer(ChangeBudget))
  end
  let fields = Map.put(state.admitted, id, item_fields(content.admission))
  let next = %{state | layout: %{state.layout | items: replace_node(state.layout.items, update)}, admitted: fields}
  Ok(record(next, patch, id_of(page), Some(id_of(section)), Some(id), Some(candidate_key(candidate.ranked.candidate))))
end

fn move_item(ctx :: Context, state :: State, ref :: ItemRef, section_ref :: SectionRef,
  anchor_ref :: Option<ItemRef>) -> State!Decision do
  let placed = item_at(ctx, state, ref)?
  let location = section_at(ctx, state, section_ref)?
  let item_id = id_of(placed.item)
  let page = id_of(location.page)
  let section = id_of(location.section)
  case anchor_ref do
    Some(anchor_ref) ->
      let anchor = item_at(ctx, state, anchor_ref)?
      let anchor_id = id_of(anchor.item)
      if anchor_id == item_id || !List.contains(refs(location.section), anchor_id) do
        return Err(Decision.Drop(InvalidAnchor))
      end
    None -> ()
  end
  if value_text(placed.item, "primitive") == "note" && id_of(placed.location.page) != page
    && List.any(page_items(state.layout, location.page), fn item -> value_text(item, "primitive") == "note" end) do
    return Err(Decision.Drop(DuplicateItem))
  end
  let prerequisites = dependencies(state, page, Some(section))
  if item_protected(placed, ["layout", "placement"])
    || section_protected(placed.location, ["items"]) || section_protected(location, ["items"]) do
    return Err(Decision.Suggest(ProtectedPath, prerequisites))
  end
  Err(Decision.Suggest(MoveRequiresAcceptance, prerequisites))
end

fn page_link(item :: JsonValue, page_id :: String) -> Bool do
  List.any([read_query_value(item, "link"), read_query_value(read_query_value(item, "config"), "row_link")],
    fn target -> value_text(target, "to") == "page" && value_text(target, "page") == page_id end)
end

fn retire_item(ctx :: Context, state :: State, patch :: ProposedPatch, ref :: ItemRef,
  requested :: PatchRetirementReason) -> State!Decision do
  let placed = item_at(ctx, state, ref)?
  let item = placed.item
  let id = id_of(item)
  let location = placed.location
  let page = id_of(location.page)
  let section = id_of(location.section)
  let desired = case requested do
    PatchRetirementReason.NoData -> RetirementReason.NoData
    PatchRetirementReason.NoViews -> RetirementReason.NoViews
    PatchRetirementReason.BrokenReference -> RetirementReason.BrokenReference
    _ -> return Err(Decision.Drop(DropReason.UnresolvedRetirement(requested)))
  end
  if item_protected(placed, [""]) || section_protected(location, ["items"]) do
    return Err(defer(ProtectedPath))
  end
  if Map.has_key(state.admitted, id) || !Map.has_key(ctx.evidence.retirements, id)
    || retirement_reason(ownership(item, ItemOrigin.User), Map.get(ctx.evidence.retirements, id), ctx.evidence.now) != Some(desired) do
    return Err(Decision.Drop(IneligibleRetirement))
  end
  if explicit_control_reference(location.page, id) do return Err(Decision.Drop(DependentReference)) end
  let ret = case ctx.budget do
    RepairOnly(ids) when desired == RetirementReason.BrokenReference && List.contains(ids, id) -> state.retires + 1
    AddAndEdit(_, _, limit, _) when state.retires < limit -> state.retires + 1
    Suggestions -> state.retires + 1
    _ -> return Err(defer(ChangeBudget))
  end
  let remaining = List.filter(refs(location.section), fn prior -> prior != id end)
  let items = List.filter(state.layout.items, fn old -> id_of(old) != id end)
  let layout = %{state.layout | items: items}
  let updated = if List.length(remaining) > 0 do
    let child = put_member(location.section, "items", JsonArray(List.map(remaining, fn id -> JsonString(id) end)))
    update_section(layout, location.page, child)
  else
    if section_protected(location, [""]) do return Err(defer(ProtectedPath)) end
    let siblings = List.filter(sections(location.page), fn old -> id_of(old) != section end)
    if List.any(siblings, fn sibling -> List.length(refs(sibling)) > 0 end) do
      let updated_page = put_member(location.page, "sections", JsonArray(siblings))
      %{layout | pages: replace_node(layout.pages, updated_page)}
    else
      if page_protected(location.page, [""]) do return Err(defer(ProtectedPath)) end
      if List.any(siblings, fn sibling -> is_original_section(ctx, page, id_of(sibling)) end) do
        return Err(Decision.Drop(DependentReference))
      end
      if List.any(items, fn item -> page_link(item, page) end) do return Err(Decision.Drop(DependentReference)) end
      %{layout | pages: List.filter(layout.pages, fn old -> id_of(old) != page end)}
    end
  end
  Ok(record(%{state | layout: updated, retires: ret}, patch, page, Some(section), Some(id), None))
end

fn set_filter_bar(ctx :: Context, state :: State, patch :: ProposedPatch, ref :: PageRef,
  controls :: List<PlannerControl>) -> State!Decision do
  let page = page_at(ctx, state, ref)?
  let id = id_of(page)
  let items = page_items(state.layout, page)
  let placed = List.map(items, fn item -> (item, admitted_fields(ctx, state, item)) end)
  let filter_bar = case prepare_filter_bar(ctx.evidence.scope, controls, placed) do
    Ok(value) -> value
    Err(reason) -> return Err(Decision.Drop(DropReason.InvalidControls(reason)))
  end
  if same_value(read_query_value(page, "filter_bar"), filter_bar) do return Err(Decision.Drop(NoChange)) end
  if page_protected(page, ["filter_bar"]) || List.any(items, fn item ->
    case find_item(state.layout, id_of(item)) do
      Some(placement) -> item_protected(placement, ["query"])
      None -> true
    end
  end) do return Err(defer(ProtectedPath)) end
  if Option.is_some(by_id(ctx.original.pages, id)) do return Err(defer(ExistingFilterBarNeedsAcceptance)) end
  let pages = replace_node(state.layout.pages, put_member(page, "filter_bar", filter_bar))
  Ok(record(%{state | layout: %{state.layout | pages: pages}}, patch, id, None, None, None))
end

fn apply_one(ctx :: Context, state :: State, patch :: ProposedPatch) -> State!Decision do
  case patch.operation do
    AddPage(ref, title, icon, anchor_ref) -> add_page(ctx, state, patch, ref, title, icon, anchor_ref)
    AddSection(page, ref, title, anchor_ref) -> add_section(ctx, state, patch, page, ref, title, anchor_ref)
    AddItem(section, candidate, copy, size) -> add_item(ctx, state, patch, section, candidate, copy, size)
    SetText(target, copy) -> set_text(ctx, state, patch, target, copy)
    SetOption(ref, option) -> set_option(ctx, state, ref, option)
    ReplaceItem(ref, candidate, copy) -> replace_item(ctx, state, patch, ref, candidate, copy)
    MoveItem(ref, section, anchor_ref) -> move_item(ctx, state, ref, section, anchor_ref)
    RetireItem(ref, reason) -> retire_item(ctx, state, patch, ref, reason)
    AddNote(section, text, bindings) -> add_note(ctx, state, patch, section, text, bindings)
    SetFilterBar(page, controls) -> set_filter_bar(ctx, state, patch, page, controls)
  end
end

fn review(ctx :: Context, state :: State, patch :: ProposedPatch) -> State do
  case apply_one(ctx, state, patch) do
    Ok(next) -> next
    Err(Decision.Drop(reason)) -> %{state | dropped: [PatchDrop { index: patch.index, reason: reason }] ++ state.dropped}
    Err(Decision.Suggest(reason, required)) ->
      case (ctx.budget, ctx.base.revision) do
        (Suggestions, None) ->
          let rejected = PatchDrop { index: patch.index, reason: DropReason.ExcludedFromBlankLayout(reason) }
          %{state | dropped: [rejected] ++ state.dropped}
        _ ->
          let suggestion = PatchSuggestion { reason: reason, patches: required ++ [patch] }
          %{state | suggestions: [suggestion] ++ state.suggestions}
      end
  end
end

fn is_filter_bar(patch :: ProposedPatch) -> Bool do
  case patch.operation do SetFilterBar(_, _) -> true; _ -> false end
end

fn retained(layout :: PatchLayout, change :: AppliedPatch) -> Bool do
  case change.patch.operation do
    RetireItem(_, _) -> true
    _ ->
      let item_survives = case change.item do
        Some(id) -> Option.is_some(by_id(layout.items, id))
        None -> true
      end
      if !item_survives do return false end
      case by_id(layout.pages, change.page) do
        None -> false
        Some(page) ->
          case change.section do
            Some(section) -> Option.is_some(by_id(sections(page), section))
            None -> true
          end
      end
  end
end

fn published_page_ref(state :: State, layout :: PatchLayout, ref :: PageRef) -> PageRef do
  case ref do
    AddedPage(alias) when Map.has_key(state.page_refs, alias) ->
      let id = Map.get(state.page_refs, alias)
      if Option.is_some(by_id(layout.pages, id)) do CurrentPage(id) else ref end
    _ -> ref
  end
end

fn published_section_ref(state :: State, layout :: PatchLayout, ref :: SectionRef) -> SectionRef do
  case ref do
    AddedSection(alias) when Map.has_key(state.section_refs, alias) ->
      let id = Map.get(state.section_refs, alias)
      if Option.is_some(find_section(layout, id)) do CurrentSection(id) else ref end
    _ -> ref
  end
end

fn published_suggestion(state :: State, layout :: PatchLayout, suggestion :: PatchSuggestion) -> PatchSuggestion do
  let page = fn ref -> published_page_ref(state, layout, ref) end
  let section = fn ref -> published_section_ref(state, layout, ref) end
  let patches = for patch in suggestion.patches do
    case patch.operation do
      AddPage(ref, title, icon, anchor) ->
        if page(ref) == ref do
          [%{patch | operation: PatchOperation.AddPage(ref, title, icon, Option.map(anchor, page))}]
        else [] end
      AddSection(parent, ref, title, anchor) ->
        if section(ref) == ref do
          [%{patch | operation: PatchOperation.AddSection(page(parent), ref, title, Option.map(anchor, section))}]
        else [] end
      AddItem(ref, candidate, copy, size) ->
        [%{patch | operation: PatchOperation.AddItem(section(ref), candidate, copy, size)}]
      MoveItem(item, ref, anchor) ->
        [%{patch | operation: PatchOperation.MoveItem(item, section(ref), anchor)}]
      AddNote(ref, text, bindings) ->
        [%{patch | operation: PatchOperation.AddNote(section(ref), text, bindings)}]
      _ -> [patch]
    end
  end
  %{suggestion | patches: List.flatten(patches)}
end

fn provenance_run_id(run :: String) -> String!String do
  if Regex.is_match(~r/\Arun_[0-9A-Za-z]{4,64}\z/, run) do return Ok(run) end
  if Regex.is_match(~r/\A(?:run_)?[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\z/, run) do
    return Ok("run_" <> Regex.replace(~r/\Arun_|-/, run, ""))
  end
  Err("dashboard patch requires a run ID or dashboard run UUID")
end

## Assemble a v1 snapshot from planner output and evidence for this authorized base.
## The caller fences publication on the same revision and revalidates accepted suggestions.
## Existing query validation metadata is retained. Changed query specs need publication validation.
pub fn assemble_dashboard_patches(base :: PatchBase, plan :: PlannerResponse, budget :: DashboardChangeBudget,
  evidence :: PatchEvidence) -> PatchAssembly!String do
  if base.project_id < 1 || base.project_id > 4294967295 || evidence.now < 0
    || plan.run != base.run || plan.base_revision != base.revision do
    return Err("dashboard patch authority does not match the project, run and base revision")
  end
  let provenance_run = provenance_run_id(base.run)?
  let total = List.length(plan.ops) + List.length(plan.dropped)
  let skipped = Set.from_list(List.map(plan.dropped, fn drop -> drop.index end))
  if total > max_operations() || Set.size(skipped) != List.length(plan.dropped)
    || List.any(plan.dropped, fn drop -> drop.index < 0 || drop.index >= total end) do
    return Err("dashboard patch plan has invalid operation indices")
  end
  let snapshot = parse_json_value(base.snapshot)?
  let original = read_layout(snapshot)?
  if Option.is_none(base.revision) && List.length(original.pages) != 0 do
    return Err("a blank revision requires an empty dashboard")
  end
  let shape = create_dashboard_shape_check()?
  shape(List.map(original.items, fn item -> remove_member(item, "validation") end))?
  let ctx = Context { base: base, original: original, evidence: evidence, budget: budget,
    limits: default_budget(), provenance_run: provenance_run, shape: shape }
  let initial = State { layout: original, page_refs: Map.new(), section_refs: Map.new(), blocked_pages: Set.new(), admitted: Map.new(),
    changes: [], suggestions: [], adds: 0, retires: 0, renames: 0,
    dropped: List.map(plan.dropped, fn drop -> PatchDrop { index: drop.index, reason: DropReason.PlannerRejected(drop.reason) } end) }
  let indices = List.filter(Range.to_list(0..total), fn index -> !Set.contains(skipped, index) end)
  let requests = List.map(List.zip(indices, plan.ops), fn((index, op)) -> ProposedPatch { index: index, operation: op } end)
  let ordered = List.filter(requests, fn patch -> !is_filter_bar(patch) end) ++ List.filter(requests, is_filter_bar)
  let reviewed = List.reduce(ordered, initial, fn state, patch -> review(ctx, state, patch) end)
  let pages = for page in reviewed.layout.pages when live_page(ctx, page) do
    put_member(page, "sections", JsonArray(List.filter(sections(page), fn section -> live_section(ctx, id_of(page), section) end)))
  end
  let layout = %{reviewed.layout | pages: pages}
  let removed = List.filter(reviewed.changes, fn change -> !retained(layout, change) end)
  let changes = List.sort(List.filter(reviewed.changes, fn change -> retained(layout, change) end),
    fn(a, b) -> a.patch.index - b.patch.index end)
  let dropped = reviewed.dropped ++ List.map(removed, fn change -> PatchDrop { index: change.patch.index, reason: EmptyContainer } end)
  let drops = List.sort(dropped, fn(a, b) -> a.index - b.index end)
  let suggestions = List.reverse(reviewed.suggestions)
  case budget do
    Suggestions ->
      let preview = if List.length(changes) > 0 do
        [PatchSuggestion { reason: Autonomy, patches: List.map(changes, fn change -> change.patch end) }]
      else
        []
      end
      Ok(PatchAssembly { snapshot: base.snapshot, changes: [], suggestions: preview ++ suggestions, dropped: drops })
    _ ->
      let updated = put_member(put_member(snapshot, "pages", JsonArray(pages)), "items", JsonArray(layout.items))
      let raw = if List.length(changes) != 0 do encode_json_value(updated)? else base.snapshot end
      let rebased = List.map(suggestions, fn suggestion -> published_suggestion(reviewed, layout, suggestion) end)
      Ok(PatchAssembly { snapshot: raw, changes: changes, suggestions: rebased, dropped: drops })
  end
end
