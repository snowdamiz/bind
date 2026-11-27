from ChatToolContract import decode_chat_tool_call
from ChatToolScope import ChatToolScope
from Logs import ClickHouseLogReader
from SearchLogs import SearchLogsConfig, search_logs

fn execute(pool :: PoolHandle) -> String!String do
  let scope = ChatToolScope {
    project_id: Option.ok_or(String.to_int(Env.get("FIXTURE_PROJECT", "")), "fixture project missing")?,
    org_id: Env.get("FIXTURE_ORG", ""),
    user_id: Env.get("FIXTURE_USER", ""),
    thread_id: Env.get("FIXTURE_THREAD", ""),
    turn_id: "00000000-0000-4000-8000-000000000001",
    cutoff_ns: Option.ok_or(String.to_int(Env.get("FIXTURE_CUTOFF_NS", "")), "fixture cutoff missing")?
  }
  let reader = ClickHouseLogReader {
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""),
    user: "bind_chat",
    password: Env.get("FIXTURE_PASSWORD", "")
  }
  let invocation = Result.map_err(decode_chat_tool_call(Env.get("FIXTURE_TOOL", "search_logs"),
    Env.get("FIXTURE_ARGUMENTS", "{}")), fn error -> error.code end)?
  let config = SearchLogsConfig {
    reader: reader,
    retention_sql: "SELECT public.fixture_logs_retention_days($1::bigint) AS days"
  }
  let result = search_logs(pool, config, scope, invocation)?
  Ok("{\"model\":#{result.model_json},\"web\":#{result.web_json}}")
end

fn main() -> Unit do
  let pool = case Pool.open(Env.get("FIXTURE_DATABASE_URL", ""), 1, 1, 5000) do
    Ok(pool) -> pool
    Err(reason) -> panic(reason)
  end
  let outcome = execute(pool)
  Pool.close(pool)
  case outcome do
    Ok(value) -> println(value)
    Err(code) -> println(Json.encode(json { error: code }))
  end
end
