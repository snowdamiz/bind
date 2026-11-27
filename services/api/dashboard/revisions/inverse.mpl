from Dashboard.Revisions.RevertOrder import inverse_order, positions
from RecordJson import JsonValue, encode_json_value, parse_json_value

type Shape do
  Dashboard
  Pages
  Page
  Sections
  Section
  Items
  Item
  Ownership
  StringIds
  Field
end deriving(Eq)

struct Collection do
  ids :: List<String>
  members :: Map<String, JsonValue>
end

pub struct DashboardInverse do
  snapshot :: String
  changes :: String
end

fn path_at(path :: String, key :: String) -> String do
  "#{path}/#{String.replace(String.replace(key, "~", "~0"), "/", "~1")}"
end

fn member(fields :: Map<String, JsonValue>, key :: String) -> Option<JsonValue> do
  if Map.has_key(fields, key) do
    Some(Map.get(fields, key))
  else
    None
  end
end

fn decimal(text :: String) -> String do
  # PostgreSQL emits plain decimals and can retain insignificant fractional zeros.
  if String.contains(text, ".") do
    Regex.replace(~r/\.?0+\z/, text, "")
  else
    text
  end
end

fn same_value(left :: JsonValue, right :: JsonValue) -> Bool do
  case (left, right) do
    (JsonNull, JsonNull) -> true
    (JsonBool(a), JsonBool(b)) -> a == b
    (JsonString(a), JsonString(b)) -> a == b
    (JsonNumber(a), JsonNumber(b)) -> decimal(a) == decimal(b)
    (JsonArray(a), JsonArray(b)) -> List.length(a) == List.length(b)
      && List.all(List.zip(a, b), fn((x, y)) -> same_value(x, y) end)
    (JsonObject(a), JsonObject(b)) ->
      let fields = Map.from_list(b)
      List.length(a) == List.length(b)
        && List.all(a, fn((key, value)) -> same_member(Some(value), member(fields, key)) end)
    _ -> false
  end
end

fn same_member(left :: Option<JsonValue>, right :: Option<JsonValue>) -> Bool do
  case (left, right) do
    (None, None) -> true
    (Some(a), Some(b)) -> same_value(a, b)
    _ -> false
  end
end

fn collection(shape :: Shape, path :: String, values :: List<JsonValue>) -> Collection!String do
  let entries = for value in values do
    let id = case (shape, value) do
      (StringIds, JsonString(id)) -> id
      (StringIds, _) -> ""
      (_, JsonObject(fields)) ->
        case member(Map.from_list(fields), "id") do
          Some(JsonString(id)) -> id
          _ -> ""
        end
      _ -> ""
    end
    if id == "" do
      return Err("dashboard_revert_invalid_snapshot #{path} (missing ID)")
    end
    let entry = (id, value)
    entry
  end
  let members = Map.from_list(entries)
  if Map.size(members) != List.length(entries) do
    return Err("dashboard_revert_invalid_snapshot #{path} (duplicate ID)")
  end
  Ok(Collection { ids: List.map(entries, fn pair -> Tuple.first(pair) end), members: members })
end

fn child_shape(shape :: Shape, key :: String) -> Shape do
  case (shape, key) do
    (Dashboard, "pages") -> Pages
    (Dashboard, "items") -> Items
    (Page, "sections") -> Sections
    (Section, "items") -> StringIds
    (Page, "ownership") -> Ownership
    (Item, "ownership") -> Ownership
    (Ownership, "user_modified") -> StringIds
    _ -> Field
  end
end

fn member_shape(shape :: Shape) -> Shape do
  case shape do
    Pages -> Page
    Sections -> Section
    Items -> Item
    _ -> Field
  end
end

fn merge_object(shape :: Shape,
  path :: String,
  earlier :: List<(String, JsonValue)>,
  applied :: List<(String, JsonValue)>,
  live :: List<(String, JsonValue)>) -> JsonValue!String do
  let before = Map.from_list(earlier)
  let target = Map.from_list(applied)
  let current = Map.from_list(live)
  let keys = Map.keys(before)
    ++ List.filter(Map.keys(current), fn key -> !Map.has_key(before, key) end)
    ++ List.filter(Map.keys(target),
      fn key -> !Map.has_key(before, key) && !Map.has_key(current, key) end)
  let parts = for key in keys do
    let value = if shape == Dashboard && key == "spec_version" do
      member(current, key)
    else
      merge_member(child_shape(shape, key),
        path_at(path, key),
        member(before, key),
        member(target, key),
        member(current, key))?
    end
    case value do
      Some(value) -> [(key, value)]
      None -> []
    end
  end
  Ok(JsonObject(List.flatten(parts)))
end

fn merge_collection(shape :: Shape,
  path :: String,
  earlier :: List<JsonValue>,
  applied :: List<JsonValue>,
  live :: List<JsonValue>) -> JsonValue!String do
  let before = collection(shape, path, earlier)?
  let target = collection(shape, path, applied)?
  let current = collection(shape, path, live)?
  let order = inverse_order(path, before.ids, target.ids, current.ids)?
  let present = Set.from_list(order)
  # A dropped ID may carry a later edit even though the inverse has no slot for it.
  for id in target.ids when !Set.contains(present, id) do
    let _ = merge_member(member_shape(shape),
      path_at(path, id),
      member(before.members, id),
      member(target.members, id),
      member(current.members, id))?
  end
  let entries = for id in order do
    let value = merge_member(member_shape(shape),
      path_at(path, id),
      member(before.members, id),
      member(target.members, id),
      member(current.members, id))?
    Option.ok_or(value, "dashboard_revert_invalid_snapshot #{path_at(path, id)}")?
  end
  Ok(JsonArray(entries))
end

fn merge_member(shape :: Shape,
  path :: String,
  earlier :: Option<JsonValue>,
  applied :: Option<JsonValue>,
  live :: Option<JsonValue>) -> Option<JsonValue>!String do
  if same_member(earlier, applied) do
    return Ok(live)
  end
  case (earlier, applied, live) do
    (Some(JsonObject(before)), Some(JsonObject(target)), Some(JsonObject(current))) ->
      Ok(Some(merge_object(shape, path, before, target, current)?))
    (Some(JsonArray(before)), Some(JsonArray(target)), Some(JsonArray(current))) when shape == Pages
      || shape == Sections
      || shape == Items
      || shape == StringIds ->
      Ok(Some(merge_collection(shape, path, before, target, current)?))
    _ ->
      if same_member(applied, live) do
        Ok(earlier)
      else
        Err("dashboard_revert_conflict #{path}")
      end
  end
end

fn children(shape :: Shape,
  parent :: JsonValue,
  key :: String,
  path :: String) -> Collection!String do
  case parent do
    JsonObject(fields) ->
      case member(Map.from_list(fields), key) do
        Some(JsonArray(values)) -> return collection(shape, path, values)
        _ -> ()
      end
    _ -> ()
  end
  Err("dashboard_revert_invalid_snapshot #{path} (expected array)")
end

fn check_references(pages :: Collection, items :: Collection) -> Unit!String do
  for (page, spec) in Map.to_list(pages.members) do
    let path = path_at("/pages", page) <> "/sections"
    let sections = children(Sections, spec, "sections", path)?
    for (section, entry) in Map.to_list(sections.members) do
      let section_items = path_at(path, section) <> "/items"
      let refs = children(StringIds, entry, "items", section_items)?
      for id in refs.ids do
        if !Map.has_key(items.members, id) do
          return Err("dashboard_revert_conflict #{path_at(section_items, id)} (missing item)")
        end
      end
    end
  end
  Ok(())
end

fn affected_ids(previous :: Collection, next :: Collection) -> List<String> do
  let shared_previous = List.filter(previous.ids, fn id -> Map.has_key(next.members, id) end)
  let old_positions = positions(shared_previous)
  let shared_next = List.filter(next.ids, fn id -> Map.has_key(previous.members, id) end)
  let new_positions = positions(shared_next)
  let changed = List.filter(previous.ids,
    fn id -> !same_member(member(previous.members, id), member(next.members, id))
      || Map.get(old_positions, id) != Map.get(new_positions, id) end)
  changed ++ List.filter(next.ids, fn id -> !Map.has_key(previous.members, id) end)
end

fn without_item_evidence(item :: JsonValue) -> JsonValue do
  case item do
    JsonObject(fields) -> JsonObject(List.filter(fields, fn((key, _)) -> key != "validation" end))
    _ -> item
  end
end

fn editable_snapshot(text :: String) -> JsonValue!String do
  let snapshot = parse_json_value(text)?
  case snapshot do
    JsonObject(fields) ->
      Ok(JsonObject(List.map(fields,
        fn entry do
          case entry do
            ("items", JsonArray(items)) -> ("items",
              JsonArray(List.map(items, without_item_evidence)))
            _ -> entry
          end
        end)))
    _ -> Ok(snapshot)
  end
end

pub fn dashboard_inverse(predecessor :: String,
  target :: String,
  current :: String,
  reason :: String) -> DashboardInverse!String do
  let before = if predecessor == "" do
    JsonObject([("pages", JsonArray([])), ("items", JsonArray([]))])
  else
    editable_snapshot(predecessor)?
  end
  let applied = editable_snapshot(target)?
  let live = editable_snapshot(current)?
  let result = merge_member(Dashboard, "", Some(before), Some(applied), Some(live))?
  let snapshot = Option.ok_or(result, "dashboard_revert_invalid_snapshot")?
  let pages = children(Pages, snapshot, "pages", "/pages")?
  let items = children(Items, snapshot, "items", "/items")?
  check_references(pages, items)?
  let changed_pages = affected_ids(children(Pages, live, "pages", "/pages")?, pages)
  let changed_items = affected_ids(children(Items, live, "items", "/items")?, items)
  let change = json { op: "revert", pages: changed_pages, items: changed_items, reason: reason }
  Ok(DashboardInverse {
    snapshot: encode_json_value(snapshot)?,
    changes: "[#{Json.encode(change)}]"
  })
end
