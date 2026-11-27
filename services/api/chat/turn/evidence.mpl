from ChatResultStore import read_model_result
from ChatToolScope import ChatToolScope
from GroundedAnswer import AnswerEvidence, AnswerGrounding, answer_grounding
from Guard import GuardedInput, request_body
from LlmTransport.Chat import chat_json_member
from RecordJson import JsonValue, encode_json_value, parse_json_value
from ResultAuthority import ResultTurn, result_thread
from ResultWire import grounding_result

pub struct QueryExchange do
  result_id :: String
  arguments :: String
end

struct WireTool do
  arguments :: String
  data :: JsonValue
end

fn member(value :: JsonValue, key :: String) -> JsonValue do
  case value do
    JsonObject(fields) -> Option.unwrap_or(chat_json_member(fields, key), JsonNull)
    _ -> JsonNull
  end
end

fn array(value :: JsonValue) -> List<JsonValue> do
  case value do
    JsonArray(items) -> items
    _ -> []
  end
end

fn string(value :: JsonValue) -> String do
  case value do
    JsonString(text) -> text
    _ -> ""
  end
end

fn wire_tools(messages :: List<JsonValue>) -> List<WireTool>!String do
  let invocations = List.flat_map(messages, fn message -> array(member(message, "tool_calls")) end)
  let arguments = Map.from_list(List.map(invocations, fn invocation ->
    (string(member(invocation, "id")), string(member(member(invocation, "function"), "arguments"))) end))
  let replies = List.filter(messages, fn message -> string(member(message, "role")) == "tool" end)
  let tools = for reply in replies do
    let id = string(member(reply, "tool_call_id"))
    if !Map.has_key(arguments, id) do return Err("chat_invalid_transcript") end
    let envelope = parse_json_value(string(member(reply, "content")))?
    WireTool { arguments: Map.get(arguments, id), data: member(envelope, "data") }
  end
  Ok(tools)
end

fn scalars(value :: JsonValue) -> List<String> do
  case value do
    JsonString(text) | JsonNumber(text) -> [text]
    JsonArray(items) -> List.flat_map(items, scalars)
    _ -> []
  end
end

fn filter_values(value :: JsonValue) -> List<String> do
  List.flat_map(array(member(value, "filters")), fn filter -> scalars(member(filter, "value")) end)
end

fn ir_literals(arguments :: JsonValue) -> List<String> do
  let ir = member(arguments, "ir")
  let time = member(ir, "time")
  let bounds = List.flat_map(["from_ns", "until_ns", "from", "until", "range"], fn key ->
    scalars(member(time, key)) end)
  let settings = List.flat_map(["limit", "top", "interval"], fn key -> scalars(member(ir, key)) end)
  let filters = List.flat_map(array(member(ir, "measures")), filter_values)
  bounds ++ settings ++ filter_values(ir) ++ filters
end

## The transport validates message order and correlation before dispatch. Match each tool
## reply to the artifact produced by that invocation, then read its authorized ledger entry.
pub fn observed_grounding(pool :: PoolHandle,
  turn :: ResultTurn,
  sealed :: GuardedInput,
  exchanges :: List<Option<QueryExchange>>,
  developer_count :: Int) -> AnswerGrounding!String do
  let wire = parse_json_value(request_body(sealed))?
  let messages = array(member(wire, "messages"))
  let users = List.filter(messages, fn message -> string(member(message, "role")) == "user" end)
  let developer = List.map(List.take(users, developer_count), fn message -> string(member(message, "content")) end)
  let tools = wire_tools(messages)?
  if List.length(tools) != List.length(exchanges) do return Err("chat_invalid_transcript") end
  let evidence = for (tool, exchange) in List.zip(tools, exchanges) do
    let source = case exchange do
      Some(source) when string(member(tool.data, "result_id")) == source.result_id -> source
      _ -> continue
    end
    let stored = case read_model_result(pool, result_thread(turn.scope), source.result_id)? do
      Some(stored) -> stored
      None -> continue
    end
    let original = parse_json_value(stored.model_json)?
    let columns = member(tool.data, "columns")
    if encode_json_value(columns)? != encode_json_value(member(original, "columns"))? do
      continue
    end
    let rows = for row in array(member(tool.data, "rows")) do
      case row do
        JsonArray(cells) -> cells
        _ -> return Err("chat_invalid_transcript")
      end
    end
    let result = grounding_result(stored, rows)?
    let original_literals = ir_literals(parse_json_value(source.arguments)?)
    let sent_literals = ir_literals(parse_json_value(tool.arguments)?)
    let literals = if original_literals == sent_literals do sent_literals else [] end
    let identifiers = List.map(array(columns), fn column -> string(member(column, "name")) end)
    (result, literals, identifiers)
  end
  let results = List.map(evidence, fn((result, _, _)) -> result end)
  Ok(answer_grounding(turn.scope.thread_id, results, AnswerEvidence {
    developer_messages: developer,
    query_literals: List.flat_map(evidence, fn((_, literals, _)) -> literals end),
    identifiers: List.flat_map(evidence, fn((_, _, identifiers)) -> identifiers end)
  }))
end
