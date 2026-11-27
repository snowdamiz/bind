from Guard import GuardBlock, GuardPolicy, GuardValue, GuardedInput, guard_request, request_body
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub fn guard_value_from_json(value :: JsonValue) -> GuardValue do
  case value do
    JsonNull -> NullValue
    JsonBool(flag) -> BoolValue(flag)
    JsonNumber(number) -> NumberValue(number)
    JsonString(text) -> TextValue(text)
    JsonArray(values) -> ArrayValue(List.map(values, guard_value_from_json))
    JsonObject(fields) -> ObjectValue(List.map(fields, fn((key, item)) -> (key, guard_value_from_json(item)) end))
  end
end

fn wire_roles(messages :: List<JsonValue>) -> List<String>!GuardBlock do
  let roles = for message in messages do
    case message do
      JsonObject([("role", JsonString(role)), ("content", JsonString(_))]) -> role
      JsonObject([("content", JsonString(_)), ("role", JsonString(role))]) -> role
      _ -> return Err(InvalidRequest)
    end
  end
  Ok(roles)
end

fn split_document(body :: String) -> (List<(String, JsonValue)>, List<String>)!GuardBlock do
  let parsed = Result.map_err(parse_json_value(body), fn _ -> InvalidRequest end)?
  case parsed do
    JsonObject(fields) ->
      let message_fields = List.filter(fields, fn((key, _)) -> key == "messages" end)
      case message_fields do
        [("messages", JsonArray(messages))] ->
          let parameters = List.filter(fields, fn((key, _)) -> key != "messages" end)
          let roles = wire_roles(messages)?
          Ok((parameters, roles))
        _ -> Err(InvalidRequest)
      end
    _ -> Err(InvalidRequest)
  end
end

pub fn seal_completion(policy :: GuardPolicy,
  template :: String,
  contents :: List<GuardValue>) -> GuardedInput!GuardBlock do
  let (parameters, roles) = split_document(template)?
  if List.length(roles) != List.length(contents) do
    return Err(InvalidRequest)
  end
  let messages = List.map(List.zip(roles, contents), fn((role, content)) ->
      ObjectValue([("role", TextValue(role)), ("content", content)])
    end)
  let fields = [("messages", ArrayValue(messages))]
    ++ List.map(parameters, fn((key, value)) -> (key, guard_value_from_json(value)) end)
  let sealed = guard_request(policy, ObjectValue(fields))?
  let (checked_parameters, checked_roles) = split_document(request_body(sealed))?
  let expected = Result.map_err(encode_json_value(JsonObject(parameters)), fn _ -> InvalidRequest end)?
  let checked = Result.map_err(encode_json_value(JsonObject(checked_parameters)), fn _ -> InvalidRequest end)?
  if roles != checked_roles || expected != checked do
    return Err(InvalidRequest)
  end
  Ok(sealed)
end
