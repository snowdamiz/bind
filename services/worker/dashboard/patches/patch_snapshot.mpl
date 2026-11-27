from DashboardRetirement import ItemOrigin, ItemOwnership
from RankingQuery import array_items, ranking_value_text, read_query_value
from RecordJson import JsonValue, encode_json_value

pub struct PatchLayout do
  pages :: List<JsonValue>
  items :: List<JsonValue>
end

pub struct PatchSection do
  page :: JsonValue
  section :: JsonValue
end

pub struct PatchPlacement do
  location :: PatchSection
  item :: JsonValue
end

pub fn value_text(value :: JsonValue, key :: String) -> String do
  Option.unwrap_or(ranking_value_text(read_query_value(value, key)), "")
end

pub fn children(value :: JsonValue, key :: String) -> List<JsonValue> do
  array_items(read_query_value(value, key))
end

pub fn id_of(value :: JsonValue) -> String = value_text(value, "id")

pub fn sections(page :: JsonValue) -> List<JsonValue> = children(page, "sections")

pub fn refs(section :: JsonValue) -> List<String> do
  List.map(children(section, "items"), fn value -> Option.unwrap_or(ranking_value_text(value), "") end)
end

pub fn by_id(values :: List<JsonValue>, id :: String) -> Option<JsonValue> do
  List.find(values, fn value -> id_of(value) == id end)
end

pub fn unique<T>(values :: List<T>) -> Bool do
  List.length(values) == Set.size(Set.from_list(values))
end

pub fn remove_member(value :: JsonValue, key :: String) -> JsonValue do
  case value do
    JsonObject(entries) -> JsonObject(List.filter(entries, fn((name, _)) -> name != key end))
    _ -> JsonObject([])
  end
end

pub fn put_member(value :: JsonValue, key :: String, child :: JsonValue) -> JsonValue do
  case value do
    JsonObject(entries) ->
      if List.any(entries, fn((name, _)) -> name == key end) do
        JsonObject(List.map(entries, fn((name, old)) -> (name, if name == key do child else old end) end))
      else
        JsonObject(entries ++ [(key, child)])
      end
    _ -> JsonObject([(key, child)])
  end
end

fn ordered_object(value :: JsonValue) -> JsonValue do
  case value do
    JsonObject(entries) ->
      let sorted = List.sort(entries, fn((left, _), (right, _)) ->
        if left < right do -1 else if left > right do 1 else 0 end
      end)
      JsonObject(List.map(sorted, fn((key, child)) -> (key, ordered_object(child)) end))
    JsonArray(entries) -> JsonArray(List.map(entries, ordered_object))
    _ -> value
  end
end

pub fn same_value(left :: JsonValue, right :: JsonValue) -> Bool do
  case (encode_json_value(ordered_object(left)), encode_json_value(ordered_object(right))) do
    (Ok(a), Ok(b)) -> a == b
    _ -> false
  end
end

pub fn replace_node(values :: List<JsonValue>, value :: JsonValue) -> List<JsonValue> do
  List.map(values, fn old -> if id_of(old) == id_of(value) do value else old end end)
end

pub fn page_items(layout :: PatchLayout, page :: JsonValue) -> List<JsonValue> do
  let ids = List.flat_map(sections(page), refs)
  List.filter(layout.items, fn item -> List.contains(ids, id_of(item)) end)
end

pub fn find_section(layout :: PatchLayout, id :: String) -> Option<PatchSection> do
  let matches = List.flat_map(layout.pages, fn page ->
    case by_id(sections(page), id) do
      Some(section) -> [PatchSection { page: page, section: section }]
      None -> []
    end
  end)
  case matches do
    [location] -> Some(location)
    _ -> None
  end
end

pub fn find_item(layout :: PatchLayout, id :: String) -> Option<PatchPlacement> do
  let locations = List.flat_map(layout.pages, fn page ->
    List.map(List.filter(sections(page), fn section -> List.contains(refs(section), id) end),
      fn section -> PatchSection { page: page, section: section } end)
  end)
  case (locations, by_id(layout.items, id)) do
    ([location], Some(item)) -> Some(PatchPlacement { location: location, item: item })
    _ -> None
  end
end

pub fn update_section(layout :: PatchLayout, page :: JsonValue, section :: JsonValue) -> PatchLayout do
  let updated = put_member(page, "sections", JsonArray(replace_node(sections(page), section)))
  %{layout | pages: replace_node(layout.pages, updated)}
end

pub fn append_item(layout :: PatchLayout, location :: PatchSection, item :: JsonValue) -> PatchLayout do
  let section = put_member(location.section, "items",
    JsonArray(children(location.section, "items") ++ [JsonString(id_of(item))]))
  update_section(%{layout | items: layout.items ++ [item]}, location.page, section)
end

pub fn ownership(value :: JsonValue, inherited :: ItemOrigin) -> ItemOwnership do
  let stored = read_query_value(value, "ownership")
  let origin = case value_text(stored, "origin") do
    "agent" -> ItemOrigin.Agent
    "system" -> ItemOrigin.System
    "user" -> ItemOrigin.User
    _ -> case stored do JsonNull -> inherited; _ -> ItemOrigin.User end
  end
  let pinned = case read_query_value(stored, "pinned") do
    JsonBool(flag) -> flag
    _ -> false
  end
  let paths = List.map(children(stored, "user_modified"), fn value ->
    Option.unwrap_or(ranking_value_text(value), "") end)
  ItemOwnership { origin: origin, pinned: pinned, user_modified: paths }
end

pub fn agent_ownership() -> JsonValue do
  JsonObject([("origin", JsonString("agent")), ("pinned", JsonBool(false)), ("user_modified", JsonArray([]))])
end

fn overlaps(left :: String, right :: String) -> Bool do
  left == "" || right == "" || left == right
    || String.starts_with(left, right <> ".") || String.starts_with(right, left <> ".")
end

fn protected(own :: ItemOwnership, paths :: List<String>) -> Bool do
  own.origin != ItemOrigin.Agent || own.pinned
    || List.any(own.user_modified, fn modified ->
      List.any(paths, fn path -> overlaps(modified, path) end)
    end)
end

pub fn page_protected(page :: JsonValue, paths :: List<String>) -> Bool do
  protected(ownership(page, ItemOrigin.User), paths)
end

pub fn section_protected(location :: PatchSection, paths :: List<String>) -> Bool do
  let section = location.section
  let page_paths = List.flat_map(paths, fn path ->
    if path == "" do ["sections", "sections." <> id_of(section)]
    else ["sections." <> path, "sections." <> id_of(section) <> "." <> path] end
  end)
  page_protected(location.page, page_paths) || protected(ownership(section, ItemOrigin.Agent), paths)
end

pub fn item_protected(placed :: PatchPlacement, paths :: List<String>) -> Bool do
  let item = placed.item
  let section_paths = List.flat_map(paths, fn path ->
    if path == "" do ["items", "items." <> id_of(item)]
    else ["items." <> path, "items." <> id_of(item) <> "." <> path] end
  end)
  section_protected(placed.location, section_paths) || protected(ownership(item, ItemOrigin.User), paths)
end

fn unique_members(value :: JsonValue) -> Bool do
  case value do
    JsonObject(entries) ->
      unique(List.map(entries, fn((name, _)) -> name end))
        && List.all(entries, fn((_, child)) -> unique_members(child) end)
    JsonArray(entries) -> List.all(entries, unique_members)
    _ -> true
  end
end

pub fn write_layout(snapshot :: JsonValue, layout :: PatchLayout) -> JsonValue do
  put_member(put_member(snapshot, "pages", JsonArray(layout.pages)), "items", JsonArray(layout.items))
end

pub fn user_modified(value :: JsonValue, paths :: List<String>, inherited :: ItemOrigin) -> JsonValue do
  let stored = read_query_value(value, "ownership")
  let owner = case stored do
    JsonNull when inherited == ItemOrigin.User -> put_member(agent_ownership(), "origin", JsonString("user"))
    JsonNull -> agent_ownership()
    _ -> stored
  end
  let prior = children(owner, "user_modified")
  let added = for path in paths when !List.any(prior, fn existing -> same_value(existing, JsonString(path)) end) do
    JsonString(path)
  end
  put_member(value, "ownership", put_member(owner, "user_modified", JsonArray(prior ++ added)))
end

pub fn read_layout(snapshot :: JsonValue) -> PatchLayout!String do
  if !unique_members(snapshot) do return Err("snapshot contains duplicate object members") end
  let (pages, items) = case (read_query_value(snapshot, "spec_version"), read_query_value(snapshot, "pages"), read_query_value(snapshot, "items")) do
    (JsonNumber("1"), JsonArray(pages), JsonArray(items)) -> (pages, items)
    _ -> return Err("expected v1 dashboard snapshot with pages and items")
  end
  let ids = List.map(items, id_of)
  let page_ids = List.map(pages, id_of)
  if !unique(ids) || !unique(page_ids) do return Err("duplicate dashboard ID") end
  for page in pages do
    if !Regex.is_match(~r/\Apg_[0-9A-Za-z]{4,64}\z/, id_of(page)) || value_text(page, "title") == "" do
      return Err("invalid dashboard page")
    end
    case read_query_value(page, "sections") do
      JsonArray(_) -> ()
      _ -> return Err("dashboard page requires a section list")
    end
    let section_ids = List.map(sections(page), id_of)
    if List.contains(section_ids, "") || !unique(section_ids) do return Err("invalid or duplicate section ID") end
    for section in sections(page) do
      case read_query_value(section, "items") do
        JsonArray(_) -> ()
        _ -> return Err("dashboard section requires an item list")
      end
    end
  end
  let links = List.flat_map(pages, fn page -> List.flat_map(sections(page), refs) end)
  if List.contains(ids, "") || !unique(links) || Set.from_list(links) != Set.from_list(ids) do
    return Err("every item must appear in exactly one dashboard section")
  end
  Ok(PatchLayout { pages: pages, items: items })
end
