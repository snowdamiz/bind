from LlmReply import ReplyError, ReplyFailure, RetryDisposition
from LlmTransport.Chat import chat_json_member, chat_tool_limit, chat_unique_members
from RecordJson import JsonValue, encode_json_value, parse_json_value

struct PartialCall do
  id :: String
  name :: String
  kind :: String
  arguments :: String
end

struct Stream do
  id :: String
  model :: String
  provider :: String
  prose :: String
  finish :: String
  usage :: Option<JsonValue>
  calls :: Map<Int, PartialCall>
end

fn invalid_stream() -> ReplyError = ReplyError { failure: InvalidResponse, retry: DoNotRetry }

fn interrupted() -> ReplyError = ReplyError { failure: ProviderInterrupted, retry: RetryOnce }

fn refused() -> ReplyError = ReplyError { failure: Refused, retry: DoNotRetry }

fn unique_json(value :: JsonValue) -> Bool do
  case value do
    JsonObject(fields) -> chat_unique_members(fields) && List.all(fields, fn((_, child)) -> unique_json(child) end)
    JsonArray(items) -> List.all(items, unique_json)
    _ -> true
  end
end

fn parse_object(raw :: String) -> List<(String, JsonValue)>!ReplyError do
  case parse_json_value(raw) do
    Ok(JsonObject(fields)) when unique_json(JsonObject(fields)) -> Ok(fields)
    _ -> Err(invalid_stream())
  end
end

fn object(fields :: List<(String, JsonValue)>, key :: String) -> List<(String, JsonValue)>!ReplyError do
  case chat_json_member(fields, key) do
    Some(JsonObject(entries)) -> Ok(entries)
    _ -> Err(invalid_stream())
  end
end

fn present(fields :: List<(String, JsonValue)>, key :: String) -> Bool do
  case chat_json_member(fields, key) do
    None | Some(JsonNull) -> false
    _ -> true
  end
end

fn text(fields :: List<(String, JsonValue)>, key :: String) -> String!ReplyError do
  case chat_json_member(fields, key) do
    Some(JsonString(value)) -> Ok(value)
    None | Some(JsonNull) -> Ok("")
    _ -> Err(invalid_stream())
  end
end

fn identity(previous :: String, observed :: String) -> String!ReplyError do
  if observed == "" || observed == previous do
    Ok(previous)
  else if previous == "" do
    Ok(observed)
  else
    Err(invalid_stream())
  end
end

fn append_call(calls :: Map<Int, PartialCall>, value :: JsonValue) -> Map<Int, PartialCall>!ReplyError do
  let fields = case value do
    JsonObject(fields) -> fields
    _ -> return Err(invalid_stream())
  end
  let index = case chat_json_member(fields, "index") do
    Some(JsonNumber(raw)) ->
      case String.to_int(raw) do
        Some(value) when value >= 0 && value < chat_tool_limit() -> value
        _ -> return Err(invalid_stream())
      end
    _ -> return Err(invalid_stream())
  end
  let previous = if Map.has_key(calls, index) do
    Map.get(calls, index)
  else
    PartialCall { id: "", name: "", kind: "", arguments: "" }
  end
  let fn_fields = case chat_json_member(fields, "function") do
    None -> []
    Some(JsonObject(entries)) -> entries
    _ -> return Err(invalid_stream())
  end
  let next = PartialCall {
    id: identity(previous.id, text(fields, "id")?)?,
    kind: identity(previous.kind, text(fields, "type")?)?,
    name: identity(previous.name, text(fn_fields, "name")?)?,
    arguments: previous.arguments <> text(fn_fields, "arguments")?
  }
  Ok(Map.put(calls, index, next))
end

fn append_calls(calls :: Map<Int, PartialCall>, items :: List<JsonValue>) -> Map<Int, PartialCall>!ReplyError do
  case items do
    [] -> Ok(calls)
    item :: rest -> append_calls(append_call(calls, item)?, rest)
  end
end

fn choice_delta(stream :: Stream, choice :: List<(String, JsonValue)>, usage_trailer :: Bool) -> Stream!ReplyError do
  let finish = text(choice, "finish_reason")?
  if present(choice, "error") || finish == "error" do
    return Err(interrupted())
  end
  case chat_json_member(choice, "index") do
    Some(JsonNumber("0")) -> ()
    _ -> return Err(invalid_stream())
  end
  if stream.finish != "" do
    case chat_json_member(choice, "delta") do
      None | Some(JsonNull) | Some(JsonObject([])) when usage_trailer && finish == stream.finish -> return Ok(stream)
      _ -> return Err(invalid_stream())
    end
  end
  let delta = object(choice, "delta")?
  let role = text(delta, "role")?
  if role != "" && role != "assistant" do
    return Err(invalid_stream())
  end
  if present(delta, "refusal") do
    return Err(refused())
  end
  if present(delta, "function_call") do
    return Err(ReplyError { failure: UnexpectedToolCall, retry: DoNotRetry })
  end
  let calls = case chat_json_member(delta, "tool_calls") do
    None | Some(JsonNull) -> stream.calls
    Some(JsonArray(items)) when List.length(items) <= chat_tool_limit() -> append_calls(stream.calls, items)?
    _ -> return Err(invalid_stream())
  end
  Ok(%{stream | prose: stream.prose <> text(delta, "content")?,
    finish: finish, calls: calls})
end

fn consume(stream :: Stream, raw :: String) -> Stream!ReplyError do
  let fields = parse_object(raw)?
  if present(fields, "error") do
    return Err(interrupted())
  end
  let observed = %{stream |
    id: identity(stream.id, text(fields, "id")?)?,
    model: identity(stream.model, text(fields, "model")?)?,
    provider: identity(stream.provider, text(fields, "provider")?)?
  }
  let updated = case chat_json_member(fields, "choices") do
    Some(JsonArray([])) -> observed
    Some(JsonArray([JsonObject(choice)])) -> choice_delta(observed, choice, present(fields, "usage"))?
    _ -> return Err(invalid_stream())
  end
  case chat_json_member(fields, "usage") do
    None | Some(JsonNull) -> Ok(updated)
    Some(JsonObject(usage)) when updated.finish != "" && Option.is_none(updated.usage) ->
      Ok(%{updated | usage: Some(JsonObject(usage))})
    _ -> Err(invalid_stream())
  end
end

fn data_lines(event :: String) -> String do
  let lines = List.filter(String.split(event, "\n"), fn line -> String.starts_with(line, "data:") end)
  String.join(List.map(lines, fn line -> String.trim(String.slice(line, 5, String.length(line))) end), "\n")
end

fn read_events(stream :: Stream, events :: List<String>, count :: Int) -> Stream!ReplyError do
  if count > 4096 do
    return Err(invalid_stream())
  end
  case events do
    [] | [_] -> Err(interrupted())
    event :: rest ->
      case data_lines(event) do
        "" -> read_events(stream, rest, count + 1)
        "[DONE]" ->
          if List.all(rest, fn tail -> data_lines(tail) == "" end) do
            Ok(stream)
          else
            Err(invalid_stream())
          end
        raw -> read_events(consume(stream, raw)?, rest, count + 1)
      end
  end
end

fn render_call(invocation :: PartialCall) -> JsonValue do
  JsonObject([("id", JsonString(invocation.id)), ("type", JsonString(invocation.kind)), ("function", JsonObject([
    ("name", JsonString(invocation.name)), ("arguments", JsonString(invocation.arguments))
  ]))])
end

fn stream_body(body :: String) -> String!ReplyError do
  let initial = Stream { id: "", model: "", provider: "", prose: "", finish: "", usage: None, calls: Map.new() }
  let lines = String.replace(String.replace(body, "\r\n", "\n"), "\r", "\n")
  let stream = read_events(initial, String.split(lines, "\n\n"), 0)?
  if stream.finish == "" do
    return Err(interrupted())
  end
  let calls = for index in 0..Map.size(stream.calls) do
    if !Map.has_key(stream.calls, index) do
      return Err(invalid_stream())
    end
    render_call(Map.get(stream.calls, index))
  end
  let message = JsonObject([("role", JsonString("assistant")), ("tool_calls", JsonArray(calls)),
    ("content", JsonString(stream.prose))])
  let choice = JsonObject([("finish_reason", JsonString(stream.finish)), ("message", message)])
  let document = JsonObject([("id", JsonString(stream.id)), ("model", JsonString(stream.model)),
    ("provider", JsonString(stream.provider)), ("usage", Option.unwrap_or(stream.usage, JsonNull)),
    ("choices", JsonArray([choice]))])
  Result.map_err(encode_json_value(document), fn _ -> invalid_stream() end)
end

## Normalize bounded SSE only after a complete response. Mesh's chunk callback cannot report HTTP status.
pub fn normalize_chat_body(response :: HttpResponse) -> String!ReplyError do
  if response.status != 200 do
    return Ok(response.body)
  end
  let content_type = if Map.has_key(response.headers, "content-type") do
    String.to_lower(Map.get(response.headers, "content-type"))
  else
    ""
  end
  if String.trim(List.head(String.split(content_type, ";"))) == "text/event-stream" do
    stream_body(response.body)
  else
    let _ = parse_object(response.body)?
    Ok(response.body)
  end
end
