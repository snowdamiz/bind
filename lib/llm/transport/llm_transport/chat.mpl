from LlmReply import ReplyError, ReplyFailure, RetryDisposition, llm_reply_choice, llm_reply_metadata
from Guard import GuardValue
from RecordJson import JsonValue, parse_json_value

pub struct ChatModelToolDefinition do
  name :: String
  description :: String
  parameters :: Json
end

pub struct ChatModelToolCall do
  # Provider ID as received. Tool history uses separate request-local correlation IDs.
  id :: String
  name :: String
  arguments :: String
end

pub struct ChatModelToolResult do
  invocation :: ChatModelToolCall
  content :: GuardValue
end

pub type ChatModelMessage do
  ChatSystem(GuardValue)
  ChatUser(GuardValue)
  ChatAssistant(GuardValue)
  ChatToolResults(List<ChatModelToolResult>)
end

pub struct ChatModelInput do
  messages :: List<ChatModelMessage>
  tools :: List<ChatModelToolDefinition>
  session_id :: String
  # Server-generated UUID v4, reused across calls in the same turn.
  result_boundary :: String
end

pub type ChatModelReply do
  AssistantProse(String)
  ToolCalls(List<ChatModelToolCall>)
end

pub struct ChatModelCompletion do
  content :: ChatModelReply
  id :: String
  model :: String
  provider :: String
  usage :: Json
  latency_ms :: Int
end

pub fn chat_tool_limit() -> Int = 3

fn argument_byte_limit() -> Int = 65_536

pub fn chat_byte_count(value :: String) -> Int = Bytes.length(Bytes.from_utf8(value))

pub fn chat_json_member(entries :: List<(String, JsonValue)>, key :: String) -> Option<JsonValue> do
  Option.map(List.find(entries, fn((name, _)) -> name == key end), fn((_, value)) -> value end)
end

pub fn chat_unique_members(entries :: List<(String, JsonValue)>) -> Bool do
  Set.size(Set.from_list(List.map(entries, fn((key, _)) -> key end))) == List.length(entries)
end

fn scope_key(key :: String) -> Bool do
  List.contains(["project_id", "org_id", "organization_id", "tenant_id", "shard_id"], key)
end

fn safe_arguments(value :: JsonValue) -> Bool do
  case value do
    JsonObject(entries) -> chat_unique_members(entries)
      && List.all(entries, fn((key, child)) -> !scope_key(key) && !String.contains(key, "\0") && safe_arguments(child) end)
    JsonArray(items) -> List.all(items, safe_arguments)
    JsonString(value) -> !String.contains(value, "\0")
    _ -> true
  end
end

fn valid_call_id(id :: String) -> Bool do
  Regex.is_match(~r/\A[A-Za-z0-9_-]{1,128}\z/, id)
end

pub fn chat_tool_schema(tool :: ChatModelToolDefinition) -> List<(String, JsonValue)>!Unit do
  if !Regex.is_match(~r/\A[A-Za-z0-9_-]{1,64}\z/, tool.name) || String.trim(tool.description) == "" do
    return Err(())
  end
  case parse_json_value(Json.encode(tool.parameters)) do
    Ok(JsonObject(schema)) ->
      case (chat_json_member(schema, "type"), chat_json_member(schema, "additionalProperties"), chat_json_member(schema, "properties")) do
        (Some(JsonString("object")), Some(JsonBool(false)), Some(JsonObject(props))) ->
          if List.any(props, fn((key, _)) -> scope_key(key) end) do
            return Err(())
          end
          Ok(schema)
        _ -> Err(())
      end
    _ -> Err(())
  end
end

## Check the bounded provider protocol. The API still owns tool-specific decoding and execution.
pub fn check_chat_arguments(invocation :: ChatModelToolCall, tools :: List<ChatModelToolDefinition>) -> JsonValue!Unit do
  if !valid_call_id(invocation.id) || chat_byte_count(invocation.arguments) > argument_byte_limit() do
    return Err(())
  end
  let definition = Option.ok_or(List.find(tools, fn tool -> tool.name == invocation.name end), ())?
  let schema = chat_tool_schema(definition)?
  let arguments = case parse_json_value(invocation.arguments) do
    Ok(JsonObject(entries)) when safe_arguments(JsonObject(entries)) -> entries
    _ -> return Err(())
  end
  let properties = case chat_json_member(schema, "properties") do
    Some(JsonObject(entries)) -> entries
    _ -> return Err(())
  end
  if !List.all(arguments, fn((key, _)) -> Option.is_some(chat_json_member(properties, key)) end) do
    return Err(())
  end
  case chat_json_member(schema, "required") do
    None -> ()
    Some(JsonArray(required)) ->
      if !List.all(required, fn value -> case value do
          JsonString(key) -> Option.is_some(chat_json_member(arguments, key))
          _ -> false
        end end) do
        return Err(())
      end
    _ -> return Err(())
  end
  Ok(JsonObject(arguments))
end

fn fail(failure :: ReplyFailure, retry :: RetryDisposition) -> ReplyError =
  ReplyError { failure: failure, retry: retry }

fn field(value :: Json, name :: String) -> String!String do
  Json.as_string(Json.object_get(value, name)?)
end

fn present(value :: Json, name :: String) -> Bool do
  case Json.object_get(value, name) do
    Ok(item) -> !Json.is_null(item)
    Err(_) -> false
  end
end

fn invocation(value :: Json) -> ChatModelToolCall!String do
  if field(value, "type") != Ok("function") do
    return Err("expected a function invocation")
  end
  let function = Json.object_get(value, "function")?
  Ok(ChatModelToolCall { id: field(value, "id")?, name: field(function, "name")?,
    arguments: field(function, "arguments")? })
end

fn tool_calls(message :: Json, tools :: List<ChatModelToolDefinition>) -> List<ChatModelToolCall>!ReplyError do
  let invalid = fail(InvalidContent, DoNotRetry)
  let items = Result.map_err(Json.object_get(message, "tool_calls"), fn _ -> invalid end)?
  let count = Result.map_err(Json.array_length(items), fn _ -> invalid end)?
  if count < 1 || count > chat_tool_limit() do
    return Err(invalid)
  end
  let calls = for index in 0..count do
    let value = Result.map_err(Json.array_get(items, index), fn _ -> invalid end)?
    let checked = Result.map_err(invocation(value), fn _ -> invalid end)?
    let _ = Result.map_err(check_chat_arguments(checked, tools), fn _ -> invalid end)?
    checked
  end
  if Set.size(Set.from_list(List.map(calls, fn item -> item.id end))) != count do
    return Err(invalid)
  end
  Ok(calls)
end

fn decode_choice(choice :: Json, tools :: List<ChatModelToolDefinition>) -> ChatModelReply!ReplyError do
  if present(choice, "error") do
    return Err(fail(ProviderInterrupted, RetryOnce))
  end
  let finish = Result.map_err(field(choice, "finish_reason"), fn _ -> fail(InvalidResponse, DoNotRetry) end)?
  case finish do
    "length" -> return Err(fail(Truncated, ReviseRequest))
    "error" -> return Err(fail(ProviderInterrupted, RetryOnce))
    "content_filter" -> return Err(fail(Refused, DoNotRetry))
    "function_call" -> return Err(fail(UnexpectedToolCall, DoNotRetry))
    _ -> ()
  end
  let message = Result.map_err(Json.object_get(choice, "message"), fn _ -> fail(InvalidResponse, DoNotRetry) end)?
  if field(message, "role") != Ok("assistant") do
    return Err(fail(InvalidResponse, DoNotRetry))
  end
  if present(message, "refusal") do
    return Err(fail(Refused, DoNotRetry))
  end
  if present(message, "function_call") do
    return Err(fail(UnexpectedToolCall, DoNotRetry))
  end
  case finish do
    "tool_calls" ->
      # Some providers emit a preamble before the invocation. A tool batch carries only the checked calls.
      Ok(ToolCalls(tool_calls(message, tools)?))
    "stop" ->
      if present(message, "tool_calls") && Json.array_length(Result.unwrap_or(Json.object_get(message, "tool_calls"), message)) != Ok(0) do
        return Err(fail(UnexpectedToolCall, DoNotRetry))
      end
      case field(message, "content") do
        Ok(content) when String.trim(content) != "" && !String.contains(content, "\0") -> Ok(AssistantProse(content))
        _ -> Err(fail(InvalidContent, DoNotRetry))
      end
    _ -> Err(fail(InvalidResponse, DoNotRetry))
  end
end

pub fn decode_chat_reply(response :: HttpResponse, model :: String, latency :: Int,
  tools :: List<ChatModelToolDefinition>) -> ChatModelCompletion!ReplyError do
  let (body, choice) = llm_reply_choice(response)?
  let content = decode_choice(choice, tools)?
  let (id, provider, usage) = llm_reply_metadata(body, model)?
  Ok(ChatModelCompletion { content: content, id: id, model: model, provider: provider,
    usage: usage, latency_ms: latency })
end

fn observed_finish(raw :: String) -> String!String do
  let body = Json.parse(raw)?
  let choices = Json.object_get(body, "choices")?
  field(Json.array_get(choices, 0)?, "finish_reason")
end

pub fn chat_finish_reason(response :: HttpResponse) -> String do
  case observed_finish(response.body) do
    Ok("tool_calls") -> "tool_calls"
    _ -> "stop"
  end
end
