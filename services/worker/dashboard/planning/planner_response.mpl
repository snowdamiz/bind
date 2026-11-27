from PatchTypes import (
  DroppedOperation, GroupSwitch, ItemEvidence, ItemRef, PageRef, PatchOperation, PatchText, PlannerContext,
  PlannerControl, PlannerResponse, SectionRef, TextTarget, group_fields, max_operations, option_wire, page_icons,
  retirement_reasons, size_presets
)
from PatchWire import (patch_array, patch_candidate, patch_choice, close_patch_object, patch_controls, patch_heading, patch_item_text, patch_note, patch_object, patch_optional_member, patch_string)
from RankingQuery import member
from RecordJson import JsonValue, parse_json_value

struct SectionLocation do
  ref :: SectionRef
  page :: PageRef
end

struct PlacedItem do
  location :: SectionLocation
  note :: Bool
  evidence :: ItemEvidence
end

struct Layout do
  pages :: Map<String, PageRef>
  sections :: Map<String, SectionLocation>
  items :: Map<String, PlacedItem>
  additions :: List<PlacedItem>
end

struct Review do
  layout :: Layout
  accepted :: List<(Int, PatchOperation)>
  dropped :: List<DroppedOperation>
end

fn current_layout(ctx :: PlannerContext) -> Layout do
  let pages = for page in ctx.pages do (page.id, CurrentPage(page.id)) end
  let sections = for page in ctx.pages do
    for section in page.sections do
      (section.id, SectionLocation { ref: CurrentSection(section.id), page: CurrentPage(page.id) })
    end
  end
  let by_section = Map.from_list(List.flatten(sections))
  let items = for section in List.flat_map(ctx.pages, fn page -> page.sections end) do
    let location = Map.get(by_section, section.id)
    for item in section.items do
      (item.id, PlacedItem { location: location, note: item.note, evidence: item.evidence })
    end
  end
  Layout { pages: Map.from_list(pages), sections: by_section, items: Map.from_list(List.flatten(items)), additions: [] }
end

fn lookup<T>(table :: Map<String, T>, id :: String) -> Option<T> do
  if Map.has_key(table, id) do Some(Map.get(table, id)) else None end
end

fn page_ref(layout :: Layout, value :: JsonValue) -> PageRef!String do
  let id = patch_string(value)?
  Option.ok_or(lookup(layout.pages, id), "unknown page reference")
end

fn section_ref(layout :: Layout, value :: JsonValue) -> SectionLocation!String do
  let id = patch_string(value)?
  Option.ok_or(lookup(layout.sections, id), "unknown section reference")
end

fn item_ref(layout :: Layout, value :: JsonValue) -> (ItemRef, PlacedItem)!String do
  let id = patch_string(value)?
  let item = Option.ok_or(lookup(layout.items, id), "unknown current item")
  Ok((CurrentItem(id), item?))
end

fn item_id(ref :: ItemRef) -> String do
  case ref do CurrentItem(id) -> id end
end

fn target(layout :: Layout, id :: String) -> TextTarget!String do
  case lookup(layout.pages, id) do
    Some(page) -> return Ok(PageTitle(page))
    None -> ()
  end
  case lookup(layout.sections, id) do
    Some(section) -> return Ok(SectionTitle(section.ref))
    None -> ()
  end
  if Map.has_key(layout.items, id) do Ok(ItemCopy(CurrentItem(id))) else Err("unknown text target") end
end

fn new_ref(id :: String, allowed :: List<String>, used :: Bool) -> Unit!String do
  if !List.contains(allowed, id) || used do return Err("invalid or reused local reference") end
  Ok(())
end

fn page_has_note(layout :: Layout, page :: PageRef) -> Bool do
  List.any(Map.values(layout.items) ++ layout.additions, fn item -> item.note && item.location.page == page end)
end

fn add_page(ctx :: PlannerContext, layout :: Layout, fields :: List<(String, JsonValue)>) -> (Layout, PatchOperation)!String do
  close_patch_object(fields, ["op", "ref", "title", "icon"], ["after"])?
  let id = patch_string(member(fields, "ref"))?
  new_ref(id, ctx.new_pages, Map.has_key(layout.pages, id))?
  let anchor = case patch_optional_member(fields, "after") do
    Some(value) -> Some(page_ref(layout, value)?)
    None -> None
  end
  let title = patch_heading(member(fields, "title"))?
  let icon = patch_choice(member(fields, "icon"), page_icons())?
  let ref = AddedPage(id)
  Ok((%{layout | pages: Map.put(layout.pages, id, ref)}, AddPage(ref, title, icon, anchor)))
end

fn add_section(ctx :: PlannerContext, layout :: Layout, fields :: List<(String, JsonValue)>) -> (Layout, PatchOperation)!String do
  close_patch_object(fields, ["op", "page", "ref", "title"], ["after"])?
  let id = patch_string(member(fields, "ref"))?
  new_ref(id, ctx.new_sections, Map.has_key(layout.sections, id))?
  let page = page_ref(layout, member(fields, "page"))?
  let anchor = case patch_optional_member(fields, "after") do
    Some(value) -> Some(section_ref(layout, value)?)
    None -> None
  end
  case anchor do
    Some(location) when location.page != page -> return Err("section anchor belongs to another page")
    _ -> ()
  end
  let ref = AddedSection(id)
  let location = SectionLocation { ref: ref, page: page }
  let title = patch_heading(member(fields, "title"))?
  Ok((%{layout | sections: Map.put(layout.sections, id, location)},
    AddSection(page, ref, title, Option.map(anchor, fn anchor -> anchor.ref end))))
end

fn add_item(ctx :: PlannerContext, layout :: Layout, fields :: List<(String, JsonValue)>) -> (Layout, PatchOperation)!String do
  close_patch_object(fields, ["op", "section", "candidate", "title", "size"], ["description"])?
  let location = section_ref(layout, member(fields, "section"))?
  let row = patch_candidate(ctx, member(fields, "candidate"))?
  let copy = patch_item_text(fields, row.evidence)?
  let size = patch_choice(member(fields, "size"), size_presets())?
  let item = PlacedItem { location: location, note: false, evidence: row.evidence }
  Ok((%{layout | additions: [item] ++ layout.additions}, AddItem(location.ref, row, copy, size)))
end

fn set_text(layout :: Layout, fields :: List<(String, JsonValue)>) -> PatchOperation!String do
  let id = patch_string(member(fields, "target"))?
  let ref = target(layout, id)?
  let copy = case ref do
    ItemCopy(_) ->
      close_patch_object(fields, ["op", "target", "title"], ["description"])?
      patch_item_text(fields, Map.get(layout.items, id).evidence)?
    _ ->
      close_patch_object(fields, ["op", "target", "title"], [])?
      PatchText { title: patch_heading(member(fields, "title"))?, description: None }
  end
  Ok(SetText(ref, copy))
end

fn set_option(layout :: Layout, fields :: List<(String, JsonValue)>) -> PatchOperation!String do
  close_patch_object(fields, ["op", "item", "option", "value"], [])?
  let (ref, item) = item_ref(layout, member(fields, "item"))?
  let name = patch_string(member(fields, "option"))?
  let value = case member(fields, "value") do
    JsonString(value) -> Json.encode_string(value)
    JsonBool(value) -> Json.encode_bool(value)
    _ -> return Err("option value must be a string or boolean")
  end
  let selected = Option.ok_or(List.find(item.evidence.options, fn option -> option_wire(option) == (name, value) end),
    "option or value is not offered for this item")?
  Ok(SetOption(ref, selected))
end

fn replace_item(ctx :: PlannerContext, layout :: Layout, fields :: List<(String, JsonValue)>) -> (Layout, PatchOperation)!String do
  close_patch_object(fields, ["op", "item", "candidate", "title"], ["description"])?
  let (ref, existing) = item_ref(layout, member(fields, "item"))?
  let row = patch_candidate(ctx, member(fields, "candidate"))?
  let copy = patch_item_text(fields, row.evidence)?
  let id = item_id(ref)
  let item = %{existing | evidence: row.evidence, note: false}
  Ok((%{layout | items: Map.put(layout.items, id, item)}, ReplaceItem(ref, row, copy)))
end

fn move_item(layout :: Layout, fields :: List<(String, JsonValue)>) -> (Layout, PatchOperation)!String do
  close_patch_object(fields, ["op", "item", "section"], ["after"])?
  let (ref, item) = item_ref(layout, member(fields, "item"))?
  let location = section_ref(layout, member(fields, "section"))?
  let anchor = case patch_optional_member(fields, "after") do
    Some(value) -> Some(item_ref(layout, value)?)
    None -> None
  end
  case anchor do
    Some((anchor, placed)) when anchor == ref || placed.location.ref != location.ref ->
      return Err("invalid item anchor in destination section")
    _ -> ()
  end
  if item.note && item.location.page != location.page && page_has_note(layout, location.page) do
    return Err("destination page already has a note")
  end
  let id = item_id(ref)
  let items = Map.put(layout.items, id, %{item | location: location})
  Ok((%{layout | items: items}, MoveItem(ref, location.ref, Option.map(anchor, fn((anchor, _)) -> anchor end))))
end

fn retire_item(layout :: Layout, fields :: List<(String, JsonValue)>) -> (Layout, PatchOperation)!String do
  close_patch_object(fields, ["op", "item", "reason_code"], [])?
  let (ref, _) = item_ref(layout, member(fields, "item"))?
  let reason = patch_choice(member(fields, "reason_code"), retirement_reasons())?
  let id = item_id(ref)
  Ok((%{layout | items: Map.delete(layout.items, id)}, RetireItem(ref, reason)))
end

fn add_note(ctx :: PlannerContext, layout :: Layout, fields :: List<(String, JsonValue)>) -> (Layout, PatchOperation)!String do
  close_patch_object(fields, ["op", "section", "text"], ["bindings"])?
  let location = section_ref(layout, member(fields, "section"))?
  if page_has_note(layout, location.page) do return Err("page already has a note") end
  let (text, bindings) = patch_note(ctx, fields)?
  let field_ids = List.flat_map(bindings, fn binding -> binding.candidate.evidence.fields end)
  let evidence = ItemEvidence { groupable: false, fields: field_ids, options: [], text_tokens: [],
    fallback: PatchText { title: "", description: None } }
  let item = PlacedItem { location: location, note: true, evidence: evidence }
  Ok((%{layout | additions: [item] ++ layout.additions}, AddNote(location.ref, text, bindings)))
end

fn set_filter_bar(ctx :: PlannerContext, layout :: Layout, fields :: List<(String, JsonValue)>) -> PatchOperation!String do
  close_patch_object(fields, ["op", "page", "controls"], [])?
  let page = page_ref(layout, member(fields, "page"))?
  let decoded = patch_controls(member(fields, "controls"), ctx.scope)?
  Ok(SetFilterBar(page, decoded))
end

fn decode_op(ctx :: PlannerContext, layout :: Layout, value :: JsonValue) -> (Layout, PatchOperation)!String do
  let fields = patch_object(value)?
  case patch_string(member(fields, "op"))? do
    "add_page" -> add_page(ctx, layout, fields)
    "add_section" -> add_section(ctx, layout, fields)
    "add_item" -> add_item(ctx, layout, fields)
    "set_text" -> Ok((layout, set_text(layout, fields)?))
    "set_option" -> Ok((layout, set_option(layout, fields)?))
    "replace_item" -> replace_item(ctx, layout, fields)
    "move_item" -> move_item(layout, fields)
    "retire_item" -> retire_item(layout, fields)
    "add_note" -> add_note(ctx, layout, fields)
    "set_filter_bar" -> Ok((layout, set_filter_bar(ctx, layout, fields)?))
    _ -> Err("unknown patch operation")
  end
end

fn groups_match(item :: PlacedItem, fields :: List<String>) -> Bool do
  let authorized = group_fields(item.evidence.options)
  List.all(fields, fn field -> List.contains(authorized, field) end)
end

fn group_switch_matches(layout :: Layout, page :: PageRef, placed :: List<PlacedItem>, switch :: GroupSwitch) -> Bool do
  let fields = List.map(switch.allowed, fn choice -> choice.value end)
  case switch.target_items do
    [] ->
      let groupable = List.filter(placed, fn item -> item.evidence.groupable end)
      List.length(groupable) > 0 && List.all(groupable, fn item -> groups_match(item, fields) end)
    targets ->
      List.all(targets, fn(ref) do
        let id = item_id(ref)
        case lookup(layout.items, id) do
          Some(item) -> item.location.page == page && groups_match(item, fields)
          None -> false
        end
      end)
  end
end

fn verify_controls(layout :: Layout, op :: PatchOperation) -> Unit!String do
  case op do
    SetFilterBar(page, controls) ->
      let placed = List.filter(Map.values(layout.items) ++ layout.additions, fn item -> item.location.page == page end)
      for control in controls do
        case control do
          FieldFilter(field) ->
            if !List.any(placed, fn item -> List.contains(item.evidence.fields, field) end) do
              return Err("field filter has no candidate on its page")
            end
          SwitchGroup(switch) ->
            if !group_switch_matches(layout, page, placed, switch) do
              return Err("group switch lacks compatible choices or targets on its page")
            end
          TimeRangeControl(_, _) -> ()
          ScopeFilter(_) -> ()
        end
      end
      ()
    _ -> ()
  end
  Ok(())
end

## Decode the original model content so duplicate keys remain observable.
## A bad envelope fences the reply. A bad operation is omitted with its zero-based index.
pub fn decode_planner_response(ctx :: PlannerContext, raw :: String) -> PlannerResponse!String do
  if Bytes.length(Bytes.from_utf8(raw)) > 65_536 do return Err("planner response exceeds byte limit") end
  let fields = patch_object(parse_json_value(raw)?)?
  close_patch_object(fields, ["run", "base_revision", "ops"], [])?
  let run = patch_string(member(fields, "run"))?
  let base = case member(fields, "base_revision") do
    JsonNull -> None
    JsonString(id) -> Some(id)
    _ -> return Err("invalid base revision")
  end
  if run != ctx.run || base != ctx.base_revision do return Err("planner run or base revision mismatch") end
  let entries = patch_array(member(fields, "ops"), 0, max_operations())?
  let initial = Review { layout: current_layout(ctx), accepted: [], dropped: [] }
  let draft = List.reduce(List.enumerate(entries), initial, fn(state, (index, value)) do
    case decode_op(ctx, state.layout, value) do
      Ok((layout, op)) -> %{state | layout: layout, accepted: [(index, op)] ++ state.accepted}
      Err(reason) -> %{state | dropped: [DroppedOperation { index: index, reason: reason }] ++ state.dropped}
    end
  end)
  let checked = List.reduce(draft.accepted, %{draft | accepted: []}, fn(state, (index, op)) do
    case verify_controls(draft.layout, op) do
      Ok(_) -> %{state | accepted: [(index, op)] ++ state.accepted}
      Err(reason) -> %{state | dropped: [DroppedOperation { index: index, reason: reason }] ++ state.dropped}
    end
  end)
  let dropped = List.sort(checked.dropped, fn(a, b) -> a.index - b.index end)
  Ok(PlannerResponse { run: run, base_revision: base,
    ops: List.map(checked.accepted, fn((_, op)) -> op end), dropped: dropped })
end
