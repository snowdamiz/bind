from RecordJson import JsonValue, encode_json_value, parse_json_value

## Checked private input. The dashboard fields come from the save or update
## tool draft. The alert field is the canonical policy, without preview readings.
pub type ActionDraft do
  SaveItem(Option<Int>, String, String)
  UpdateItem(Int, String, String)
  CreateAlert(String, String)
end

pub struct EncodedDraft do
  kind :: String
  target_id :: String
  base_revision :: String
  body :: String
end

fn draft_bytes(body :: String) -> Int do
  Bytes.length(Bytes.from_utf8(body))
end

fn without_validation(fields :: List<(String, JsonValue)>) -> JsonValue do
  JsonObject(List.filter(fields, fn((key, _)) -> key != "validation" end))
end

fn scrub_items(item :: JsonValue) -> JsonValue do
  case item do
    JsonObject(fields) -> without_validation(fields)
    value -> value
  end
end

fn field(fields :: List<(String, JsonValue)>, name :: String) -> Option<JsonValue> do
  case List.filter(fields, fn((key, _)) -> key == name end) do
    [(_, value)] -> Some(value)
    _ -> None
  end
end

fn has_id(fields :: List<(String, JsonValue)>, id :: String) -> Bool do
  case field(fields, "id") do
    Some(JsonString(value)) -> value == id
    _ -> false
  end
end

fn save_snapshot(fields :: List<(String, JsonValue)>, id :: String) -> JsonValue!String do
  let items = case field(fields, "items") do
    Some(JsonArray(items)) -> items
    _ -> return Err("action_invalid")
  end
  let targets = List.filter(items, fn item do
    case item do
      JsonObject(entry) -> has_id(entry, id)
      _ -> false
    end
  end)
  case (field(fields, "spec_version"), field(fields, "pages"), targets) do
    (Some(JsonNumber(version)), Some(JsonArray(pages)), [_]) ->
      Ok(JsonObject([("spec_version", JsonNumber(version)), ("pages", JsonArray(pages)),
        ("items", JsonArray(List.map(items, scrub_items)))]))
    _ -> Err("action_invalid")
  end
end

fn checked_body(kind :: String, id :: String, raw :: String) -> String!String do
  if draft_bytes(raw) > 1048576 do return Err("action_invalid") end
  let object = Result.map_err(parse_json_value(raw), fn _ -> "action_invalid" end)?
  let fields = case object do
    JsonObject(fields) -> fields
    _ -> return Err("action_invalid")
  end
  let body = case kind do
    "save_item" -> save_snapshot(fields, id)?
    _ ->
      if !has_id(fields, id) do return Err("action_invalid") end
      without_validation(fields)
  end
  let encoded = Result.map_err(encode_json_value(body), fn _ -> "action_invalid" end)?
  if draft_bytes(encoded) > 1048576 do return Err("action_invalid") end
  Ok(encoded)
end

pub fn encode_draft(draft :: ActionDraft) -> EncodedDraft!String do
  let (kind, id, revision, raw) = case draft do
    SaveItem(base, item, snapshot) -> ("save_item", item, base, snapshot)
    UpdateItem(base, item, replacement) -> ("update_item", item, Some(base), replacement)
    CreateAlert(rule, policy) -> ("create_alert", rule, None, policy)
  end
  let pattern = if kind == "create_alert" do ~r/\Aalr_[A-Za-z0-9]{4,64}\z/ else ~r/\Aitm_[A-Za-z0-9]{4,64}\z/ end
  if !Regex.is_match(pattern, id) do return Err("action_invalid") end
  let base = case revision do
    Some(value) when value > 0 -> "#{value}"
    Some(_) -> return Err("action_invalid")
    None -> ""
  end
  let body = checked_body(kind, id, raw)?
  Ok(EncodedDraft { kind: kind, target_id: id, base_revision: base, body: body })
end

pub fn decode_draft(row :: Map<String, String>) -> ActionDraft!String do
  let id = Map.get(row, "target_id")
  let body = Map.get(row, "draft")
  let base = String.to_int(Map.get(row, "base_revision"))
  case Map.get(row, "kind") do
    "save_item" -> Ok(SaveItem(base, id, body))
    "update_item" -> Ok(UpdateItem(Option.ok_or(base, "action_store_unavailable")?, id, body))
    "create_alert" -> Ok(CreateAlert(id, body))
    _ -> Err("action_store_unavailable")
  end
end
