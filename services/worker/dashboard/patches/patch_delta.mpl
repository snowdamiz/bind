from PatchSnapshot import PatchLayout, id_of, put_member, remove_member, same_value, sections, unique
from PatchWire import close_patch_object, patch_object, patch_optional_member, patch_string
from RankingQuery import member
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn number_token(token :: String) -> String do
  let parts = case Regex.captures(~r/\A(-?)([0-9]+)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/, token) do
    Some(parts) -> parts
    None -> return token
  end
  let fraction = List.get(parts, 3)
  let digits = Regex.replace(~r/\A0+/, List.get(parts, 2) <> fraction, "")
  if digits == "" do return "0" end
  let mantissa = Regex.replace(~r/0+\z/, digits, "")
  let exponent = case List.get(parts, 4) do
    "" -> 0
    raw ->
      case String.to_int(Regex.replace(~r/\A\+/, raw, "")) do
        Some(exp) when exp >= -200000 && exp <= 200000 -> exp
        _ -> return token
      end
  end
  let scale = exponent - String.length(fraction) + String.length(digits) - String.length(mantissa)
  List.get(parts, 1) <> mantissa <> "e#{scale}"
end

fn canonical(value :: JsonValue) -> JsonValue do
  case value do
    JsonObject(fields) ->
      let sorted = List.sort(fields, fn((a, _), (b, _)) -> if a < b do -1 else if a > b do 1 else 0 end end)
      JsonObject(List.map(sorted, fn((key, child)) -> (key, canonical(child)) end))
    JsonArray(values) -> JsonArray(List.map(values, canonical))
    JsonNumber(token) -> JsonNumber(number_token(token))
    _ -> value
  end
end

## Account for the object ordering and numeric spelling changes introduced by JSONB.
pub fn snapshot_digest(value :: JsonValue) -> String!String do
  let encoded = encode_json_value(canonical(value))?
  Ok(Crypto.sha256_hex(Bytes.from_utf8(encoded)))
end

fn keyed(nodes :: List<JsonValue>, wrap :: Fun(JsonValue) -> JsonValue) -> JsonValue do
  JsonObject([("order", JsonArray(List.map(nodes, fn node -> JsonString(id_of(node)) end))),
    ("nodes", JsonObject(List.map(nodes, fn node -> (id_of(node), wrap(node)) end)))])
end

fn unchanged(node :: JsonValue) -> JsonValue = node

fn keyed_layout(layout :: PatchLayout) -> JsonValue do
  JsonObject([("pages", keyed(layout.pages, fn page ->
    JsonObject([("page", remove_member(page, "sections")), ("sections", keyed(sections(page), unchanged))])
  end)), ("items", keyed(layout.items, unchanged))])
end

## Keep replacement fragments as JSON text so Mesh Json cannot round decimal tokens.
fn replacement(value :: JsonValue) -> JsonValue!String do
  Ok(JsonArray([JsonString(encode_json_value(value)?)]))
end

fn diff(previous :: JsonValue, next :: JsonValue) -> JsonValue!String do
  case (previous, next) do
    (JsonObject(old), JsonObject(new)) ->
      let before = Map.from_list(old)
      let updated = Map.from_list(new)
      let removed = for (key, _) in old when !Map.has_key(updated, key) do
        (key, JsonArray([]))
      end
      let changed = for (key, value) in new when !Map.has_key(before, key) || !same_value(Map.get(before, key), value) do
        let edit = if Map.has_key(before, key) do diff(Map.get(before, key), value)? else replacement(value)? end
        let entry = (key, edit)
        entry
      end
      Ok(JsonObject(removed ++ changed))
    _ -> replacement(next)
  end
end

pub fn layout_delta(previous :: PatchLayout, next :: PatchLayout) -> JsonValue!String do
  diff(keyed_layout(previous), keyed_layout(next))
end

fn edit(previous :: JsonValue, change :: JsonValue, depth :: Int) -> JsonValue!String do
  if depth > 64 do return Err("dashboard delta nesting exceeds its limit") end
  let before = Map.from_list(patch_object(previous)?)
  let fields = patch_object(change)?
  let edited = for (key, value) in fields do
    let update = case value do
      JsonArray([]) when Map.has_key(before, key) -> None
      JsonArray([JsonString(new)]) -> Some(parse_json_value(new)?)
      JsonObject(_) when Map.has_key(before, key) -> Some(edit(Map.get(before, key), value, depth + 1)?)
      _ -> return Err("invalid dashboard delta command")
    end
    (key, update)
  end
  Ok(List.reduce(edited, previous, fn(node, (key, update)) ->
    case update do Some(value) -> put_member(node, key, value); None -> remove_member(node, key) end
  end))
end

fn unkey(value :: JsonValue) -> List<(String, JsonValue)>!String do
  let fields = patch_object(value)?
  close_patch_object(fields, ["order", "nodes"], [])?
  let nodes = Map.from_list(patch_object(member(fields, "nodes"))?)
  let order = case member(fields, "order") do
    JsonArray(order) -> for id in order do patch_string(id)? end
    _ -> return Err("invalid dashboard layout order")
  end
  if !unique(order) || List.length(order) != Map.size(nodes) || !List.all(order, fn id -> Map.has_key(nodes, id) end) do
    return Err("dashboard layout delta has inconsistent IDs")
  end
  Ok(List.map(order, fn id -> (id, Map.get(nodes, id)) end))
end

fn plain_nodes(value :: JsonValue) -> List<JsonValue>!String do
  let entries = unkey(value)?
  let nodes = for (id, node) in entries do
    if id_of(node) != id do return Err("dashboard delta changed a node ID") end
    node
  end
  Ok(nodes)
end

pub fn apply_layout_delta(previous :: PatchLayout, delta :: JsonValue) -> PatchLayout!String do
  let updated = patch_object(edit(keyed_layout(previous), delta, 0)?)?
  close_patch_object(updated, ["pages", "items"], [])?
  let entries = unkey(member(updated, "pages"))?
  let pages = for (id, node) in entries do
    let fields = patch_object(node)?
    close_patch_object(fields, ["page", "sections"], [])?
    let page = member(fields, "page")
    let page_fields = patch_object(page)?
    if id_of(page) != id || Option.is_some(patch_optional_member(page_fields, "sections")) do
      return Err("invalid page node in dashboard delta")
    end
    let sections = plain_nodes(member(fields, "sections"))?
    put_member(page, "sections", JsonArray(sections))
  end
  let items = plain_nodes(member(updated, "items"))?
  Ok(PatchLayout { pages: pages, items: items })
end
