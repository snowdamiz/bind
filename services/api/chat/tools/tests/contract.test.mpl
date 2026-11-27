from ChatToolContract import (
  chat_argument_json,
  chat_tool_definitions,
  chat_tool_name,
  decode_chat_tool_call
)

fn required(name :: String, raw :: String) -> Unit do
  case decode_chat_tool_call(name, raw) do
    Ok(invocation) -> assert(chat_tool_name(invocation.tool) == name)
    Err(error) -> panic("#{name} rejected: #{error.code} at #{error.path}")
  end
end

fn refused(name :: String, raw :: String, code :: String, path :: String) -> Unit do
  case decode_chat_tool_call(name, raw) do
    Ok(_) -> panic("#{name} accepted an invalid tool call")
    Err(error) ->
      assert(error.code == code)
      assert(error.path == path)
  end
end

test("the ten chat tools share the same names and closed outer schema with the decoder") do
  let samples = [
    ("get_schema", """{"event_id":"evt_Orders"}"""),
    ("run_query",
      """{"ir":{"kind":"scalar","source":{"scope":"project"}},"purpose":"Order count"}"""),
    ("search_logs", "{}"),
    ("search_code", """{"query":"logOrder","kind":"callers","include_snippet":true}"""),
    ("get_dashboard", """{"page_id":"pg_Overview"}"""),
    ("preview_item", """{"item":{"primitive":"metric_tile"}}"""),
    ("save_item",
      """{"preview_id":"a0000000-0000-4000-8000-000000000001","new_page_title":"Volume"}"""),
    ("update_item", """{"item_id":"itm_Total","patch":{"description":null,"link":null}}"""),
    ("create_alert", """{"rule":{"type":"threshold"},"channel_ids":["chn_a"]}"""),
    ("explain_item", """{"item_id":"itm_Total"}""")
  ]
  let definitions = case chat_tool_definitions() do
    Ok(entries) -> entries
    Err(reason) -> panic(reason)
  end
  assert(List.map(definitions, fn entry -> entry.name end) == List.map(samples,
      fn((name, _)) -> name end))
  for entry in definitions do
    case Json.object_get(entry.parameters, "additionalProperties") do
      Ok(value) -> assert(Json.encode(value) == "false")
      Err(reason) -> panic(reason)
    end
  end
  for (name, raw) in samples do
    required(name, raw)
  end
end

test("exclusive arguments and owned IDs fail before tool dispatch") do
  refused("other_tool", "{}", "unknown_tool", "name")
  refused("get_schema", "{}", "exclusive_arguments", "arguments")
  refused("get_schema",
    """{"query":"Orders","event_id":"evt_Orders"}""",
    "exclusive_arguments",
    "arguments")
  refused("run_query",
    """{"ir":{},"sql":"SELECT 1","purpose":"Count"}""",
    "exclusive_arguments",
    "arguments")
  refused("run_query", """{"sql":"SELECT 1"}""", "invalid_argument", "arguments.purpose")
  refused("get_dashboard", """{"page_id":"pg_short-id"}""", "invalid_argument", "arguments.page_id")
  refused("explain_item", """{"item_id":"itm_Total\\n"}""", "invalid_argument", "arguments.item_id")
  refused("save_item",
    """{"preview_id":"preview","page_id":"pg_Overview"}""",
    "invalid_argument",
    "arguments.preview_id")
  refused("save_item",
    """{"preview_id":"a0000000-0000-4000-8000-000000000001"}""",
    "exclusive_arguments",
    "arguments")
end

test("bounds and closed edits reject invalid tool inputs") do
  refused("search_logs", """{"limit":201}""", "invalid_argument", "arguments.limit")
  refused("search_logs", """{"limit":1.5}""", "invalid_argument", "arguments.limit")
  refused("search_code", """{"query":"x","kind":"regex"}""", "invalid_argument", "arguments.kind")
  refused("search_code",
    """{"query":"x","kind":"text","url":"https://outside.example"}""",
    "unknown_argument",
    "arguments")
  refused("preview_item",
    """{"item":{"id":"itm_CannotSetId"}}""",
    "invalid_argument",
    "arguments.item")
  refused("update_item",
    """{"item_id":"itm_Total","patch":{"ownership":{}}}""",
    "invalid_argument",
    "arguments.patch")
  refused("update_item",
    """{"item_id":"itm_Total","patch":{}}""",
    "invalid_argument",
    "arguments.patch")
  refused("create_alert",
    """{"rule":{},"channel_ids":["chn_A","chn_A"]}""",
    "invalid_argument",
    "arguments.channel_ids")
  refused("create_alert", """{"rule":{}}""", "invalid_argument", "arguments.channel_ids")
  refused("create_alert",
    """{"rule":{},"channel_ids":[]}""",
    "invalid_argument",
    "arguments.channel_ids")
  refused("get_schema", String.repeat(" ", 65_537), "arguments_too_large", "arguments")
  refused("get_schema",
    "{\"query\":\"" <> String.repeat("界", 172) <> "\"}",
    "invalid_argument",
    "arguments.query")
end

test("model JSON cannot set tenant authority or discard duplicates") do
  refused("get_dashboard", """{"project_id":42}""", "invalid_arguments", "arguments")
  refused("run_query",
    """{"ir":{"source":{"org_id":"other"}},"purpose":"Count"}""",
    "invalid_arguments",
    "arguments")
  refused("preview_item",
    """{"item":{"query":{"kind":"series","kind":"scalar"}}}""",
    "invalid_arguments",
    "arguments")
  refused("search_logs", """{"limit":1,"limit":2}""", "invalid_arguments", "arguments")
  refused("get_schema", """{"query":"\\u0000"}""", "invalid_arguments", "arguments")
  let payload = """{"ir":{"kind":"scalar","limits":{"exact":9007199254740993}},"purpose":"Count"}"""
  case decode_chat_tool_call("run_query", payload) do
    Ok(invocation) ->
      assert(chat_argument_json(invocation,
        "ir") == Ok("""{"kind":"scalar","limits":{"exact":9007199254740993}}"""))
    Err(error) -> panic(error.code)
  end
end
