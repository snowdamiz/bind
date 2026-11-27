from ChatToolContract import decode_chat_tool_call
from ChatToolScope import ChatToolScope
from Logs import ClickHouseLogReader
from PreviewItem import PreviewTurnBudget, preview_item, preview_item_model_payload
from QueryExecution import start_query_executor
from RecordJson import JsonValue, encode_json_value

fn env_int(name :: String, default :: Int) -> Int do
  Option.unwrap_or(String.to_int(Env.get(name, "")), default)
end

fn run(pool :: PoolHandle) -> Unit!String do
  let input = Env.get("PREVIEW_ARGUMENTS", "")
  let invocation = case decode_chat_tool_call("preview_item", input) do
    Ok(invocation) -> invocation
    Err(error) ->
      println(Json.encode(json { code: error.code, path: error.path }))
      return Ok(())
  end
  let endpoint = Env.get("PREVIEW_CLICKHOUSE", "")
  let reader = ClickHouseLogReader { endpoint: endpoint, user: "bind_chat", password: "" }
  let executor = start_query_executor(reader, Some(%{reader | user: "bind_chat_long"}))?
  let scope = ChatToolScope {
    project_id: env_int("PREVIEW_PROJECT", 1),
    org_id: Env.get("PREVIEW_ORG", ""),
    user_id: Env.get("PREVIEW_USER", ""),
    thread_id: Env.get("PREVIEW_THREAD", ""),
    turn_id: "00000000-0000-4000-8000-000000000001",
    cutoff_ns: env_int("PREVIEW_CUTOFF", 0)
  }
  let budget = PreviewTurnBudget {
    queries_left: env_int("PREVIEW_QUERIES", 6),
    rows_left: env_int("PREVIEW_ROWS", 3_000_000_000),
    deadline_ns: Monotonic.now_nanos() + env_int("PREVIEW_TIME_MS", 10_000) * 1_000_000
  }
  let attempt = preview_item(pool, executor, invocation, scope, budget)
  println(Json.encode(preview_item_model_payload(attempt)))
  let left = attempt.budget
  println(Json.encode(json { queries_left: left.queries_left, rows_left: left.rows_left }))
  case attempt.outcome do
    Err(error) -> println(Json.encode(json { counts_as_repair: error.counts_as_repair }))
    Ok(preview) ->
      println(encode_json_value(preview.item)?)
      for evidence in preview.results do
        let view = JsonObject([
          ("binding", JsonString(evidence.binding)),
          ("rows", JsonArray(evidence.rows)),
          ("duration_ms", JsonNumber("#{evidence.duration_ms}"))
        ])
        println(encode_json_value(view)?)
      end
      ()
  end
  Ok(())
end

fn main() -> Unit do
  let pool = case Pool.open(Env.get("PREVIEW_DATABASE_URL", ""), 1, 1, 5_000) do
    Ok(pool) -> pool
    Err(reason) -> panic(reason)
  end
  let result = run(pool)
  Pool.close(pool)
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end
