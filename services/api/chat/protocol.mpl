from ChatActions import ActionReceipt, action_outcome_fields
from RecordJson import JsonValue, parse_json_value

pub type ChatCommand do
  Ask(Int, Option<String>, String, String)
  Resume(Int, String, Int)
  Confirm(Int, String, String)
  Cancel(Int, String, String)
end

pub fn chat_uuid(value :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/, value)
end

fn uuid(value :: JsonValue) -> String!String do
  case value do
    JsonString(id) when chat_uuid(id) -> Ok(id)
    _ -> Err("invalid_frame")
  end
end

fn integer(value :: JsonValue, min :: Int, max :: Int) -> Int!String do
  case value do
    JsonNumber(token) ->
      case String.to_int(token) do
        Some(parsed) when parsed >= min && parsed <= max && "#{parsed}" == token -> Ok(parsed)
        _ -> Err("invalid_frame")
      end
    _ -> Err("invalid_frame")
  end
end

fn exact_fields(fields :: Map<String, JsonValue>, names :: List<String>) -> Bool do
  Map.size(fields) == List.length(names)
    && List.all(names, fn name -> Map.has_key(fields, name) end)
end

fn question(value :: JsonValue) -> String!String do
  case value do
    JsonString(text) ->
      if String.trim(text) == ""
        || String.contains(text, "\0")
        || Bytes.length(Bytes.from_utf8(text)) > 6000 do
        Err("invalid_question")
      else
        Ok(text)
      end
    _ -> Err("invalid_frame")
  end
end

pub fn decode_chat_command(raw :: String) -> ChatCommand!String do
  if Bytes.length(Bytes.from_utf8(raw)) > 65_536 do
    return Err("frame_too_large")
  end
  let entries = case parse_json_value(raw) do
    Ok(JsonObject(entries)) -> entries
    _ -> return Err("invalid_frame")
  end
  let fields = Map.from_list(entries)
  if Map.size(fields) != List.length(entries)
    || !Map.has_key(fields, "kind")
    || !Map.has_key(fields, "seq")
    || !Map.has_key(fields, "thread_id") do
    return Err("invalid_frame")
  end
  let seq = integer(Map.get(fields, "seq"), 1, 9_007_199_254_740_991)?
  let thread = Map.get(fields, "thread_id")
  case Map.get(fields, "kind") do
    JsonString("ask") when exact_fields(fields,
      ["kind", "seq", "thread_id", "request_id", "text"]) ->
      let id = case thread do
        JsonNull -> None
        _ -> Some(uuid(thread)?)
      end
      let request = uuid(Map.get(fields, "request_id"))?
      Ok(Ask(seq, id, request, question(Map.get(fields, "text"))?))
    JsonString("resume") when exact_fields(fields, ["kind", "seq", "thread_id", "after_seq"]) ->
      Ok(Resume(seq, uuid(thread)?, integer(Map.get(fields, "after_seq"), 0, 9_007_199_254_740_991)?))
    JsonString("confirm") when exact_fields(fields, ["kind", "seq", "thread_id", "action_id"]) ->
      Ok(Confirm(seq, uuid(thread)?, uuid(Map.get(fields, "action_id"))?))
    JsonString("cancel") when exact_fields(fields, ["kind", "seq", "thread_id", "turn_id"]) ->
      Ok(Cancel(seq, uuid(thread)?, uuid(Map.get(fields, "turn_id"))?))
    _ -> Err("invalid_frame")
  end
end

pub fn chat_command_seq(command :: ChatCommand) -> Int do
  case command do
    Ask(seq, _, _, _) -> seq
    Resume(seq, _, _) -> seq
    Confirm(seq, _, _) -> seq
    Cancel(seq, _, _) -> seq
  end
end

pub fn chat_error_frame(reply_to :: Int, code :: String) -> String do
  Json.encode(json { kind: "error", seq: 0, reply_to: reply_to, code: code })
end

pub fn chat_applied_action_frame(reply_to :: Int, thread :: String, receipt :: ActionReceipt) -> String do
  let (kind, target, version) = action_outcome_fields(receipt.outcome)
  Json.encode(json { kind: "action", status: "applied", seq: 0, reply_to: reply_to,
    thread_id: thread, action_id: receipt.action_id, action_kind: kind, target_id: target, version: version })
end

## The receipt and replay encoders supply these fields on every durable frame.
pub fn stored_chat_frame_sequence(raw :: String) -> Int!String do
  let frame = Json.parse(raw)?
  Json.as_int(Json.object_get(frame, "seq")?)
end

pub fn stored_chat_frame_kind(raw :: String, request_id :: String) -> Option<String> do
  let identity = fn() do
    let frame = Json.parse(raw)?
    let request = Json.as_string(Json.object_get(frame, "request_id")?)?
    let kind = Json.as_string(Json.object_get(frame, "kind")?)?
    Ok((request, kind))
  end
  case identity() do
    Ok((request, kind)) when request == request_id -> Some(kind)
    _ -> None
  end
end
