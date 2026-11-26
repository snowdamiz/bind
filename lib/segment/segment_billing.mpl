from Record import RawRecord
from RecordJson import JsonValue, encode_json_value

pub fn minimum_billable_bytes() -> Int = 200

fn utf8_length(text :: String) -> Int do
  Bytes.length(Bytes.from_utf8(text))
end

fn body_bytes(record :: RawRecord) -> Int!String do
  case record.body do
    Some(JsonString(text)) -> Ok(utf8_length(text))
    Some(value) -> Ok(utf8_length(encode_json_value(value)?))
    None ->
      case record.tpl do
        Some(tpl) ->
          let value = JsonObject([
            ("strings", JsonArray(List.map(tpl.strings, fn text -> JsonString(text) end))),
            ("args", JsonArray(tpl.args))
          ])
          Ok(utf8_length(encode_json_value(value)?))
        None -> Ok(0)
      end
  end
end

## Section 13 measures the scrubbed payload and applies a 200-byte floor.
pub fn billable_bytes(record :: RawRecord) -> Int!String do
  let body = body_bytes(record)?
  let attrs = List.reduce(Map.to_list(record.attrs),
    0,
    fn total, pair do
      let (key, value) = pair
      total + utf8_length(key) + utf8_length(value)
    end)
  let edge = case record.edge do
    Some(capture) -> utf8_length(encode_json_value(JsonObject(Map.to_list(capture.fields)))?)
    None -> 0
  end
  let bytes = body + attrs + edge
  let minimum = minimum_billable_bytes()
  Ok(if bytes < minimum do
    minimum
  else
    bytes
  end)
end
