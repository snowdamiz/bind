from CandidatePayload import Candidate, array
from DashboardRanking import RankedCandidate
from DashboardPatches import AppliedPatch, DropReason, PatchDrop
from PatchDelta import snapshot_digest
from PatchSnapshot import PatchLayout, by_id, remove_member, sections, value_text, write_layout
from PatchTypes import PatchOperation
from RankIdentity import candidate_key, key_string
from RankingQuery import read_query_value
from RecordJson import JsonValue, encode_json_value

struct Target do
  kind :: String
  id :: String
  before :: Option<JsonValue>
  published :: Option<JsonValue>
end

pub struct PublicationEffects do
  changes :: Json
  applied :: Json
  count :: Int
end

pub fn content_digest(snapshot :: JsonValue, layout :: PatchLayout) -> String!String do
  let items = List.map(layout.items, fn item -> remove_member(item, "validation") end)
  snapshot_digest(write_layout(snapshot, %{layout | items: items}))
end

fn target(old :: PatchLayout, next :: PatchLayout, change :: AppliedPatch) -> Target do
  let old_page = by_id(old.pages, change.page)
  let next_page = by_id(next.pages, change.page)
  case (change.item, change.section) do
    (Some(id), _) -> Target { kind: "item", id: id, before: by_id(old.items, id), published: by_id(next.items, id) }
    (None, Some(id)) -> Target { kind: "section", id: id,
      before: Option.and_then(old_page, fn page -> by_id(sections(page), id) end),
      published: Option.and_then(next_page, fn page -> by_id(sections(page), id) end) }
    _ -> Target { kind: "page", id: change.page, before: old_page, published: next_page }
  end
end

fn field(node :: Option<JsonValue>, key :: String) -> JsonValue do
  read_query_value(Option.unwrap_or(node, JsonNull), key)
end

fn changed(node :: Target, key :: String) -> Bool!String do
  let before = snapshot_digest(field(node.before, key))?
  let published = snapshot_digest(field(node.published, key))?
  Ok(before != published)
end

fn operation(change :: AppliedPatch, node :: Target) -> String!String do
  let added = Option.is_none(node.before) && Option.is_some(node.published)
  case change.patch.operation do
    AddPage(_, _, _, _) when added -> Ok("add_page")
    AddSection(_, _, _, _) when added -> Ok("add_section")
    AddItem(_, _, _, _) when added -> Ok("add_item")
    AddNote(_, _, _) when added -> Ok("add_note")
    ReplaceItem(_, _, _) when Option.is_some(node.before) && Option.is_some(node.published) ->
      if changed(node, "query")? do Ok("replace_item") else Err("dashboard replacement has no query effect") end
    RetireItem(_, _) when Option.is_some(node.before) && Option.is_none(node.published) -> Ok("retire_item")
    SetText(_, _) when Option.is_some(node.published) ->
      if changed(node, "title")? || changed(node, "description")? do Ok("set_text") else Ok("") end
    SetFilterBar(_, _) when Option.is_some(node.published) ->
      if changed(node, "filter_bar")? do Ok("set_filter_bar") else Ok("") end
    _ -> Err("dashboard operation does not match its resolved target")
  end
end

fn candidate_effect(kind :: String, change :: AppliedPatch, node :: Target) -> Option<(String, String)>!String do
  case (change.patch.operation, change.candidate) do
    (AddItem(_, choice, _, _), Some(key)) | (ReplaceItem(_, choice, _), Some(key)) ->
      let candidate = choice.ranked.candidate
      let archetype = candidate.archetype
      if candidate_key(candidate) != key || !Regex.is_match(~r/\A[0-9a-f]{64}\z/, key_string(key))
        || value_text(field(node.published, "ownership"), "origin") != "agent"
        || value_text(field(node.published, "provenance"), "archetype") != archetype do
        return Err("dashboard #{kind} candidate does not match the published item")
      end
      Ok(Some((key_string(key), archetype)))
    (AddItem(_, _, _, _), _) | (ReplaceItem(_, _, _), _) -> Err("dashboard candidate effect has no admitted binding")
    _ -> Ok(None)
  end
end

fn rename_title(node :: Target, kind :: String) -> Option<String> do
  let before = value_text(Option.unwrap_or(node.before, JsonNull), "title")
  let published = value_text(Option.unwrap_or(node.published, JsonNull), "title")
  if (kind == "set_text" || kind == "replace_item") && before != "" && published != "" && before != published do
    Some(published)
  else
    None
  end
end

fn metadata(change :: AppliedPatch, kind :: String, binding :: Option<(String, String)>,
  rename :: Option<String>, node :: Target) -> Json!String do
  let location = List.flat_map([("section", change.section), ("item", change.item)], fn((field, id)) ->
    case id do Some(value) -> [(field, JsonString(value))]; None -> [] end
  end)
  let attribution = case binding do
    Some((key, archetype)) -> [("candidate_key", JsonString(key)), ("archetype", JsonString(archetype))]
    None ->
      let archetype = value_text(field(node.before, "provenance"), "archetype")
      if kind == "retire_item" && archetype != "" do [("archetype", JsonString(archetype))] else [] end
  end
  let title = case rename do Some(title) -> [("rename_to", JsonString(title))]; None -> [] end
  let value = JsonObject([("op", JsonString(kind)), ("index", JsonNumber("#{change.patch.index}")),
    ("page", JsonString(change.page))] ++ location ++ attribution ++ title)
  Json.parse(encode_json_value(value)?)
end

## Use the final snapshot for every effect. Walk backwards so only the final
## writer claims a repeated edit, including a rename following a repair.
pub fn publication_effects(old :: PatchLayout, next :: PatchLayout,
  changes :: List<AppliedPatch>) -> PublicationEffects!String do
  let (_, _, details, applied) = List.reduce(List.reverse(changes), Ok((Set.new(), Set.new(), [], [])),
    fn(result, change) do
      let (edits, renames, details, applied) = result?
      let node = target(old, next, change)
      let kind = operation(change, node)?
      let edit = (node.id, kind)
      if kind == "" || Set.contains(edits, edit) do return Ok((edits, renames, details, applied)) end
      let binding = candidate_effect(kind, change, node)?
      let rename = if Set.contains(renames, node.id) do None else rename_title(node, kind) end
      let rename_row = case rename do
        Some(title) -> [json { op: "rename", target_kind: node.kind, target_id: node.id, title: title }]
        None -> []
      end
      let candidate_row = case binding do
        Some((key, archetype)) -> [json { op: kind, item: node.id, candidate_key: key, archetype: archetype }]
        None -> []
      end
      let renames = if Option.is_some(rename) do Set.add(renames, node.id) else renames end
      let detail = metadata(change, kind, binding, rename, node)?
      Ok((Set.add(edits, edit), renames, [detail] ++ details, candidate_row ++ rename_row ++ applied))
    end)?
  Ok(PublicationEffects { changes: array(details), applied: array(applied), count: List.length(details) })
end

pub fn drop_evidence(drop :: PatchDrop) -> Json do
  let reason = case drop.reason do
    PlannerRejected(_) -> "planner_rejected"
    UnknownReference -> "unknown_reference"
    ReusedReference -> "reused_reference"
    InvalidAnchor -> "invalid_anchor"
    CandidateRejected(_) -> "candidate_rejected"
    DuplicateItem -> "duplicate_item"
    NoChange -> "no_change"
    EmptyContainer -> "empty_container"
    InvalidShape(_) -> "invalid_shape"
    IneligibleRetirement -> "ineligible_retirement"
    UnresolvedRetirement(_) -> "unresolved_retirement"
    UnprovenRepair -> "unproven_repair"
    MissingOptionOffer -> "missing_option_offer"
    InvalidControls(_) -> "invalid_controls"
    DependentReference -> "dependent_reference"
    SuppressedRename -> "suppressed_rename"
    ExcludedFromBlankLayout(_) -> "excluded_from_blank_layout"
  end
  json { index: drop.index, reason: reason }
end
