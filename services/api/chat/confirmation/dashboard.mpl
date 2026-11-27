from ChatActions import ChatDashboardPublication
from ChatUpdateItem import rebuild_update_item
from DashboardReferences import dashboard_member
from PatchSnapshot import (
  PatchLayout, by_id, children, find_item, id_of, put_member, read_layout, remove_member,
  replace_node, same_value, value_text
)
from RecordJson import JsonValue, encode_json_value, parse_json_value
from SaveItemSnapshot import SaveItemTarget, place_save_item

fn invalid_draft(_reason :: String) -> String = "action_invalid"

fn change(operation :: String, kind :: String, id :: String, reason :: String) -> JsonValue do
  JsonObject([("op", JsonString(operation)), (kind, JsonString(id)), ("reason", JsonString(reason))])
end

pub fn rebuild_save(current :: String, stored :: String, id :: String) -> ChatDashboardPublication!String do
  let base = Result.map_err(parse_json_value(current), invalid_draft)?
  let proposed = Result.map_err(parse_json_value(stored), invalid_draft)?
  let pages = children(base, "pages")
  let layout = PatchLayout { pages: children(proposed, "pages"), items: children(proposed, "items") }
  let placed = Option.ok_or(find_item(layout, id), "action_invalid")?
  let page = placed.location.page
  let page_id = id_of(page)
  let (target, page_op) = case by_id(pages, page_id) do
    Some(_) -> (SaveItemTarget.ExistingPage(page_id), "change_page")
    None -> (SaveItemTarget.NewPage(value_text(page, "title")), "add_page")
  end
  let preview = remove_member(remove_member(remove_member(placed.item, "id"), "ownership"), "provenance")
  let encoded = Result.map_err(encode_json_value(preview), invalid_draft)?
  let suffix = String.slice(id, 4, String.length(id))
  let rebuilt = Result.map_err(place_save_item(current, encoded, target, suffix), invalid_draft)?
  let candidate = Result.map_err(parse_json_value(rebuilt.snapshot), invalid_draft)?
  # The pending store keeps the three placement fields. Keep other top-level
  # fields from the head and require the stored placement to match exactly.
  for key in ["spec_version", "pages", "items"] do
    if !same_value(dashboard_member(candidate, key), dashboard_member(proposed, key)) do
      return Err("action_invalid")
    end
  end
  let summary = "Saved a chat item to the dashboard."
  let changes = Result.map_err(encode_json_value(JsonArray([
    change(page_op, "page", page_id, summary), change("add_item", "item", id, summary)
  ])), invalid_draft)?
  Ok(ChatDashboardPublication { snapshot: rebuilt.snapshot, summary: summary, changes: changes })
end

pub fn rebuild_update(current :: String, stored :: String, id :: String) -> ChatDashboardPublication!String do
  let base = Result.map_err(parse_json_value(current), invalid_draft)?
  let layout = Result.map_err(read_layout(base), invalid_draft)?
  let placed = Option.ok_or(find_item(layout, id), "action_invalid")?
  let proposed = Result.map_err(parse_json_value(stored), invalid_draft)?
  let replacement = Result.map_err(rebuild_update_item(placed.item, proposed), invalid_draft)?
  let items = replace_node(layout.items, replacement)
  let snapshot = Result.map_err(encode_json_value(put_member(base, "items", JsonArray(items))), invalid_draft)?
  let summary = "Updated a dashboard item from chat."
  let changes = Result.map_err(encode_json_value(JsonArray([change("change_item", "item", id, summary)])), invalid_draft)?
  Ok(ChatDashboardPublication { snapshot: snapshot, summary: summary, changes: changes })
end
