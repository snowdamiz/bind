from RecordJson import JsonValue, encode_json_value, parse_json_value

pub type ChatToolKind do
  GetSchema
  RunQuery
  SearchLogs
  SearchCode
  GetDashboard
  PreviewItem
  SaveItem
  UpdateItem
  CreateAlert
  ExplainItem
end deriving(Eq)

pub struct ChatToolDefinition do
  name :: String
  description :: String
  parameters :: Json
end

pub struct ChatToolInputError do
  code :: String
  path :: String
end

pub struct ChatToolCall do
  tool :: ChatToolKind
  arguments :: Map<String, JsonValue>
end

type ChatArgumentShape do
  Text(Int, Int)
  Pattern(String)
  Choice(List<String>)
  Whole(Int, Int)
  Flag
  Object
  ArrayBound(Int)
  Channels
  DraftItem
  ItemPatch
end

struct Field do
  name :: String
  shape :: ChatArgumentShape
  required :: Bool
end

struct Tool do
  kind :: ChatToolKind
  name :: String
  description :: String
  fields :: List<Field>
  alternatives :: List<String>
end

fn field(name :: String, shape :: ChatArgumentShape) -> Field = Field {
  name: name,
  shape: shape,
  required: true
}

fn optional(name :: String, shape :: ChatArgumentShape) -> Field = Field {
  name: name,
  shape: shape,
  required: false
}

fn custom_id(prefix :: String) -> ChatArgumentShape = ChatArgumentShape.Pattern("^"
  <> prefix
  <> "[A-Za-z0-9]{4,64}$")

fn uuid() -> ChatArgumentShape = ChatArgumentShape.Pattern("^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$")

fn tool(kind :: ChatToolKind,
  name :: String,
  description :: String,
  fields :: List<Field>,
  choices :: List<String>) -> Tool do
  Tool { kind: kind, name: name, description: description, fields: fields, alternatives: choices }
end

fn tools() -> List<Tool> do
  [
    tool(GetSchema,
      "get_schema",
      "Find event types, fields and entities in this project.",
      [optional("query", Text(1, 512)), optional("event_id", custom_id("evt_"))],
      ["query", "event_id"]),
    tool(RunQuery,
      "run_query",
      "Read a scoped Query IR or logical SQL result.",
      [optional("ir", Object), optional("sql", Text(1, 16_384)), field("purpose", Text(1, 240))],
      ["ir", "sql"]),
    tool(SearchLogs,
      "search_logs",
      "Find matching logs in a bounded time window.",
      [
        optional("text", Text(1, 500)),
        optional("filters", ArrayBound(16)),
        optional("time", Object),
        optional("limit", Whole(1, 200))
      ],
      []),
    tool(SearchCode,
      "search_code",
      "Search indexed logging call sites by text, symbol, caller or event.",
      [
        field("query", Text(1, 512)),
        field("kind", Choice(["text", "symbol", "callers", "event"])),
        optional("path_glob", Text(1, 512)),
        optional("include_snippet", Flag)
      ],
      []),
    tool(GetDashboard,
      "get_dashboard",
      "Read page, section and item metadata.",
      [optional("page_id", custom_id("pg_"))],
      []),
    tool(PreviewItem,
      "preview_item",
      "Validate and run a dashboard item draft.",
      [field("item", DraftItem)],
      []),
    tool(SaveItem,
      "save_item",
      "Prepare a reviewed change that adds a previously previewed item.",
      [
        field("preview_id", uuid()),
        optional("page_id", custom_id("pg_")),
        optional("new_page_title", Text(1, 160))
      ],
      ["page_id", "new_page_title"]),
    tool(UpdateItem,
      "update_item",
      "Prepare a reviewed change to an existing item.",
      [field("item_id", custom_id("itm_")), field("patch", ItemPatch)],
      []),
    tool(CreateAlert,
      "create_alert",
      "Prepare a reviewed alert rule and its backtest.",
      [field("rule", Object), field("channel_ids", Channels)],
      []),
    tool(ExplainItem,
      "explain_item",
      "Read an item, provenance and available evidence.",
      [field("item_id", custom_id("itm_"))],
      [])
  ]
end

fn shape_schema(shape :: ChatArgumentShape) -> String do
  case shape do
    Text(minimum, maximum) -> "{\"type\":\"string\",\"minLength\":#{minimum},\"maxLength\":#{maximum}}"
    Pattern(pattern) -> "{\"type\":\"string\",\"pattern\":" <> Json.encode_string(pattern) <> "}"
    Choice(names) -> "{\"type\":\"string\",\"enum\":"
      <> encoded_array(List.map(names, Json.encode_string))
      <> "}"
    Whole(minimum, maximum) -> "{\"type\":\"integer\",\"minimum\":#{minimum},\"maximum\":#{maximum}}"
    Flag -> "{\"type\":\"boolean\"}"
    Object -> "{\"type\":\"object\"}"
    ArrayBound(maximum) -> "{\"type\":\"array\",\"maxItems\":#{maximum}}"
    Channels -> "{\"type\":\"array\",\"minItems\":1,\"maxItems\":16,\"uniqueItems\":true,\"items\":{\"type\":\"string\",\"pattern\":\"^chn_[A-Za-z0-9]{1,64}$\"}}"
    DraftItem -> "{\"type\":\"object\",\"not\":{\"required\":[\"id\"]}}"
    ItemPatch -> "{\"type\":\"object\",\"minProperties\":1,\"additionalProperties\":false,\"properties\":{"
      <> "\"title\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":160},"
      <> "\"description\":{\"type\":[\"string\",\"null\"],\"maxLength\":500},"
      <> "\"query\":{\"type\":\"object\"},\"config\":{\"type\":\"object\"},"
      <> "\"link\":{\"type\":[\"object\",\"null\"]},\"layout\":{\"type\":\"object\"}}}"
  end
end

fn encoded_array(values :: List<String>) -> String = "[" <> String.join(values, ",") <> "]"

fn definition(entry :: Tool) -> ChatToolDefinition!String do
  let properties = List.map(entry.fields,
    fn(field) -> Json.encode_string(field.name) <> ":" <> shape_schema(field.shape) end)
  let required = List.map(List.filter(entry.fields, fn field -> field.required end),
    fn field -> Json.encode_string(field.name) end)
  let exclusive = List.map(entry.alternatives,
    fn name -> "{\"required\":[" <> Json.encode_string(name) <> "]}" end)
  let tail = if exclusive == [] do
    ""
  else
    ",\"oneOf\":" <> encoded_array(exclusive)
  end
  let schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{"
    <> String.join(properties, ",")
    <> "},\"required\":"
    <> encoded_array(required)
    <> tail
    <> "}"
  let parameters = Json.parse(schema)?
  Ok(ChatToolDefinition {
    name: entry.name,
    description: entry.description,
    parameters: parameters
  })
end

pub fn chat_tool_definitions() -> List<ChatToolDefinition>!String do
  let definitions = for entry in tools() do
    definition(entry)?
  end
  Ok(definitions)
end

pub fn chat_tool_name(kind :: ChatToolKind) -> String do
  case List.find(tools(), fn entry -> entry.kind == kind end) do
    Some(entry) -> entry.name
    None -> ""
  end
end

fn bounded_text(text :: String, minimum :: Int, maximum :: Int) -> Bool do
  let length = Bytes.length(Bytes.from_utf8(text))
  length >= minimum
    && length <= maximum
    && !String.contains(text, "\0")
    && (minimum == 0 || String.trim(text) != "")
end

fn valid_patch(key :: String, value :: JsonValue) -> Bool do
  case (key, value) do
    ("title", JsonString(title)) -> bounded_text(title, 1, 160)
    ("description", JsonString(description)) -> bounded_text(description, 0, 500)
    ("description", JsonNull) | ("link", JsonNull) -> true
    ("query", JsonObject(_)) | ("config", JsonObject(_)) | ("link", JsonObject(_)) | ("layout", JsonObject(_)) -> true
    _ -> false
  end
end

fn valid_channel(value :: JsonValue) -> Bool do
  case value do
    JsonString(id) -> Regex.is_match(~r/\Achn_[A-Za-z0-9]{1,64}\z/, id)
    _ -> false
  end
end

fn valid_shape(shape :: ChatArgumentShape, value :: JsonValue) -> Bool do
  case (shape, value) do
    (Text(low, high), JsonString(text)) -> bounded_text(text, low, high)
    (Pattern(pattern), JsonString(text)) ->
      case Regex.compile(pattern) do
        Ok(regex) -> String.trim(text) == text && Regex.is_match(regex, text)
        Err(_) -> false
      end
    (Choice(choices), JsonString(text)) -> List.contains(choices, text)
    (Whole(low, high), JsonNumber(text)) ->
      case String.to_int(text) do
        Some(number) -> number >= low && number <= high && "#{number}" == text
        None -> false
      end
    (Flag, JsonBool(_)) | (Object, JsonObject(_)) -> true
    (ArrayBound(maximum), JsonArray(entries)) -> List.length(entries) <= maximum
    (Channels, JsonArray(entries)) ->
      let ids = List.flat_map(entries,
        fn entry -> case entry do
          JsonString(id) -> [id]
          _ -> []
        end end)
      entries != []
        && List.length(entries) <= 16
        && List.all(entries, valid_channel)
        && Set.size(Set.from_list(ids)) == List.length(ids)
    (DraftItem, JsonObject(entries)) -> !List.any(entries, fn((key, _)) -> key == "id" end)
    (ItemPatch, JsonObject(entries)) ->
      let checks = for (key, child) in entries do
        valid_patch(key, child)
      end
      List.length(checks) > 0 && List.all(checks, fn passed -> passed end)
    _ -> false
  end
end

fn safe_tree(value :: JsonValue) -> Bool do
  case value do
    JsonObject(entries) ->
      let keys = List.map(entries, fn((key, _)) -> key end)
      let reserved = ["project_id", "org_id", "organization_id", "tenant_id", "shard_id"]
      Set.size(Set.from_list(keys)) == List.length(keys)
        && List.all(entries,
          fn((key, child)) -> !List.contains(reserved, key) && safe_tree(child) end)
    JsonArray(values) -> List.all(values, safe_tree)
    JsonString(text) -> !String.contains(text, "\0")
    _ -> true
  end
end

fn input_error(code :: String, path :: String) -> ChatToolInputError = ChatToolInputError {
  code: code,
  path: path
}

## Validate the raw arguments before their first JSON decoding. The concrete
## tools then lower their Query IR, ItemSpec and rule objects with the same
## repository validators used by the normal API.
pub fn decode_chat_tool_call(name :: String, raw :: String) -> ChatToolCall!ChatToolInputError do
  let entry = case List.find(tools(), fn entry -> entry.name == name end) do
    Some(entry) -> entry
    None -> return Err(input_error("unknown_tool", "name"))
  end
  if Bytes.length(Bytes.from_utf8(raw)) > 65_536 do
    return Err(input_error("arguments_too_large", "arguments"))
  end
  let fields = case parse_json_value(raw) do
    Ok(JsonObject(fields)) when safe_tree(JsonObject(fields)) -> fields
    _ -> return Err(input_error("invalid_arguments", "arguments"))
  end
  let provided = Map.from_list(fields)
  let allowed = Set.from_list(List.map(entry.fields, fn field -> field.name end))
  if List.any(fields, fn((key, _)) -> !Set.contains(allowed, key) end) do
    return Err(input_error("unknown_argument", "arguments"))
  end
  if entry.alternatives != []
    && List.length(List.filter(entry.alternatives,
      fn key -> Map.has_key(provided, key) end)) != 1 do
    return Err(input_error("exclusive_arguments", "arguments"))
  end
  let invalid = List.find(entry.fields,
    fn field -> if Map.has_key(provided, field.name) do
      !valid_shape(field.shape, Map.get(provided, field.name))
    else
      field.required
    end end)
  case invalid do
    Some(field) -> Err(input_error("invalid_argument", "arguments." <> field.name))
    None -> Ok(ChatToolCall { tool: entry.kind, arguments: provided })
  end
end

pub fn chat_argument_json(invocation :: ChatToolCall, name :: String) -> String!String do
  if Map.has_key(invocation.arguments, name) do
    encode_json_value(Map.get(invocation.arguments, name))
  else
    Err("missing chat tool argument")
  end
end
