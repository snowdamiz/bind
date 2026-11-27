from DashboardReferences import dashboard_member, string
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub type SaveItemTarget do
  ExistingPage(String)
  NewPage(String)
end

pub struct SaveItemPlacement do
  page_id :: String
  section_id :: String
  item_id :: String
  snapshot :: String
end

fn member_list(value :: JsonValue, key :: String) -> List<JsonValue>!String do
  case dashboard_member(value, key) do
    JsonArray(values) -> Ok(values)
    _ -> Err("save_item_invalid_shape")
  end
end

fn replace_member(value :: JsonValue, key :: String, next :: JsonValue) -> JsonValue do
  case value do
    JsonObject(fields) ->
      JsonObject(List.filter(fields, fn ((name, _)) -> name != key end) ++ [(key, next)])
    _ -> value
  end
end

fn node_id(node :: JsonValue) -> String = string(dashboard_member(node, "id"))

fn user_ownership() -> JsonValue do
  JsonObject([("origin", JsonString("user")), ("pinned", JsonBool(false)), ("user_modified", JsonArray([]))])
end

fn overview(id :: String, item :: String) -> JsonValue do
  JsonObject([("id", JsonString(id)), ("title", JsonString("Overview")), ("items", JsonArray([JsonString(item)]))])
end

fn add_to_page(page :: JsonValue, fallback :: String, item :: String) -> (JsonValue, String)!String do
  case member_list(page, "sections")? do
    [] -> Ok((replace_member(page, "sections", JsonArray([overview(fallback, item)])), fallback))
    first :: rest ->
      let refs = member_list(first, "items")?
      let updated = replace_member(first, "items", JsonArray(refs ++ [JsonString(item)]))
      Ok((replace_member(page, "sections", JsonArray([updated] ++ rest)), node_id(first)))
  end
end

fn next_order(pages :: List<JsonValue>) -> Int!String do
  let high = List.reduce(List.enumerate(pages), -1, fn (highest, (index, page)) do
    let order = case dashboard_member(page, "order") do
      JsonNumber(token) -> Option.unwrap_or(String.to_int(token), index)
      _ -> index
    end
    if order > highest do order else highest end
  end)
  if high == 9223372036854775807 do
    return Err("save_item_invalid_shape")
  end
  Ok(high + 1)
end

fn add_page(pages :: List<JsonValue>, id :: String, title :: String, section :: JsonValue) -> JsonValue!String do
  let order = next_order(pages)?
  Ok(JsonObject([
    ("id", JsonString(id)), ("title", JsonString(title)), ("order", JsonNumber("#{order}")),
    ("filter_bar", JsonObject([("controls", JsonArray([]))])),
    ("sections", JsonArray([section])), ("ownership", user_ownership())
  ]))
end

fn preview_item(raw :: String, item_id :: String) -> JsonValue!String do
  if Bytes.length(Bytes.from_utf8(raw)) > 65536 do
    return Err("save_item_too_large")
  end
  case parse_json_value(raw) do
    Ok(JsonObject(fields)) ->
      let keys = List.map(fields, fn ((name, _)) -> name end)
      if Set.size(Set.from_list(keys)) != List.length(keys)
        || List.contains(keys, "id") || List.contains(keys, "validation") do
        return Err("save_item_invalid_shape")
      end
      let content = List.filter(fields, fn ((key, _)) -> key != "ownership" && key != "provenance" end)
      Ok(JsonObject(content ++ [("id", JsonString(item_id)), ("ownership", user_ownership()),
        ("provenance", JsonObject([("created_by", JsonString("chat"))]))]))
    _ -> Err("save_item_invalid_shape")
  end
end

pub fn place_save_item(raw_snapshot :: String, raw_item :: String, target :: SaveItemTarget,
  suffix :: String) -> SaveItemPlacement!String do
  let base = Result.map_err(parse_json_value(raw_snapshot), fn _ -> "save_item_invalid_shape" end)?
  let pages = member_list(base, "pages")?
  let items = member_list(base, "items")?
  let id = "itm_" <> suffix
  let section = "sec_" <> suffix
  if List.any(items, fn value -> node_id(value) == id end) do
    return Err("save_item_id_conflict")
  end
  let item = preview_item(raw_item, id)?
  let (updated, page_id, section_id) = case target do
    ExistingPage(page_id) ->
      let page = Option.ok_or(List.find(pages, fn value -> node_id(value) == page_id end),
        "save_item_page_unavailable")?
      let (changed, section_id) = add_to_page(page, section, id)?
      (List.map(pages, fn value -> if node_id(value) == page_id do changed else value end end),
        page_id, section_id)
    NewPage(title) ->
      let page_id = "pg_" <> suffix
      if List.any(pages, fn value -> node_id(value) == page_id end) do
        return Err("save_item_id_conflict")
      end
      let page = add_page(pages, page_id, title, overview(section, id))?
      (pages ++ [page], page_id, section)
  end
  let snapshot = replace_member(replace_member(base, "pages", JsonArray(updated)), "items", JsonArray(items ++ [item]))
  let encoded = Result.map_err(encode_json_value(snapshot), fn _ -> "save_item_invalid_shape" end)?
  Ok(SaveItemPlacement { page_id: page_id, section_id: section_id, item_id: id, snapshot: encoded })
end
