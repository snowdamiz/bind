from ChatToolContract import ChatToolCall, decode_chat_tool_call
from ChatToolScope import ChatToolScope
from ChatUpdateItem import UpdateItemRequest, prepare_update_item, update_item_model_result
from Logs import ClickHouseLogReader
from QueryExecution import start_query_executor
from RecordJson import encode_json_value

fn draft(pool :: PoolHandle, invocation :: ChatToolCall) -> Json!String do
  let endpoint = Env.get("UPDATE_READER", "")
  let executor = if endpoint == "" do
    None
  else
    let hot = ClickHouseLogReader { endpoint: endpoint, user: "save_dash", password: "" }
    let cold = ClickHouseLogReader { endpoint: endpoint, user: "save_dash_long", password: "" }
    Some(start_query_executor(hot, Some(cold))?)
  end
  let scope = ChatToolScope {
    project_id: Env.get_int("UPDATE_PROJECT", 1), org_id: Env.get("UPDATE_ORG", ""),
    user_id: Env.get("UPDATE_USER", ""), thread_id: Env.get("UPDATE_THREAD", ""),
    turn_id: "80000000-0000-4000-8000-000000000004", cutoff_ns: Env.get_int("UPDATE_CUTOFF", 0)
  }
  let request = UpdateItemRequest {
    expected_head: Env.get_int("UPDATE_HEAD", 1), call_index: Env.get_int("UPDATE_INDEX", 2),
    query_slots: Env.get_int("UPDATE_SLOTS", 6),
    deadline_ns: Monotonic.now_nanos() + Env.get_int("UPDATE_DEADLINE_MS", 7000) * 1_000_000
  }
  let prepared = prepare_update_item(pool, executor, scope, invocation, request)?
  let model = Json.parse(update_item_model_result(prepared)?)?
  let replacement = Json.parse(encode_json_value(prepared.replacement)?)?
  let head = "#{prepared.expected_head}"
  Ok(json { model: model, replacement: replacement, page_id: prepared.page_id,
    expected_head: head, deletion_epoch: prepared.deletion_epoch,
    idempotency_key: prepared.idempotency_key, user_modified_added: prepared.user_modified_added })
end

fn run() -> Json!String do
  let raw = File.read(Env.get("UPDATE_INPUT", ""))?
  let invocation = case decode_chat_tool_call("update_item", raw) do
    Ok(checked) -> checked
    Err(reason) -> return Ok(json { error: reason.code, path: reason.path })
  end
  let pool = Pool.open(Env.get("UPDATE_PG", ""), 1, 2, 2000)?
  let outcome = draft(pool, invocation)
  Pool.close(pool)
  outcome
end

fn main() -> Unit do
  case run() do
    Ok(result) -> println(Json.encode(result))
    Err(reason) -> println(Json.encode(json { error: reason }))
  end
end
