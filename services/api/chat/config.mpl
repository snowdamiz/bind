from Chat.Dispatch import ChatDispatchConfig
from Chat.Turn import ChatTurnConfig, ChatTurnRoute
from ChatToolScope import ChatToolScope
from Guard import GuardPolicy, model_host
from LlmClient import LlmRoute, LlmTier, validate_llm_route
from Logs import ClickHouseLogReader
from QueryExecution import QueryExecutor, start_query_executor
from ResultAuthority import ResultTurn, lock_turn
from SearchLogs import SearchLogsConfig, live_search_logs_config

pub struct ChatExecutionConfig do
  database_url :: String
  dispatch :: ChatDispatchConfig
  meter_pool :: PoolHandle
  fast :: ChatTurnRoute
  strong :: ChatTurnRoute
end

fn credential_file(path :: String, category :: String) -> String!String do
  if !String.starts_with(path, "/") do
    return Err("chat execution requires an absolute #{category} credential file path")
  end
  let contents = Result.map_err(File.read(path), fn _ -> "chat #{category} credential is unavailable" end)?
  let value = String.trim(contents)
  if value == "" do return Err("chat #{category} credential is empty") end
  Ok(value)
end

fn configured_route(tier :: LlmTier, prefix :: String) -> ChatTurnRoute!String do
  let route = LlmRoute { tier: tier, model: Env.get("#{prefix}_MODEL", ""),
    endpoints: List.map(String.split(Env.get("#{prefix}_ENDPOINTS", ""), ","), String.trim) }
  let _ = Result.map_err(validate_llm_route(route, true), fn _ -> "invalid chat route for #{prefix}" end)?
  let reserve = Env.get_int("#{prefix}_RESERVED_NUSD", 0)
  if reserve < 1 do return Err("#{prefix}_RESERVED_NUSD must be a positive cost bound") end
  Ok(ChatTurnRoute { route: route, reserved_nusd: reserve })
end

fn meter_identity(pool :: PoolHandle) -> (String, String, Bool)!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let rows = Pg.query(conn, """
      SELECT current_user AS role, current_database() AS db,
        NOT (role.rolsuper OR role.rolbypassrls) AND current_user = session_user
          AND has_function_privilege('public.llm_reserve(bigint,uuid,integer,text,text,text,integer,bigint)', 'EXECUTE')
          AND has_function_privilege(
            'public.llm_finalize(bigint,uuid,integer,text,bigint,text,integer,integer,integer,integer,integer,integer,text)',
            'EXECUTE') AS metering
      FROM pg_catalog.pg_roles AS role WHERE role.rolname = current_user
      """, [])?
    case rows do
      [row] -> Ok((Map.get(row, "role"), Map.get(row, "db"), Map.get(row, "metering") == "t"))
      _ -> Err("chat metering identity unavailable")
    end
  end)
end

fn open_chat_meter(pool :: PoolHandle, url :: String) -> PoolHandle!String do
  let (api_user, db, _) = Result.map_err(meter_identity(pool), fn _ -> "chat API database identity is unavailable" end)?
  let meter = Result.map_err(Pool.open(url, 1, 4, 1500), fn _ -> "chat metering connection failed" end)?
  case meter_identity(meter) do
    Ok((user, target_db, true)) when user != api_user && target_db == db -> Ok(meter)
    _ ->
      Pool.close(meter)
      Err("chat metering requires a separate authorized login to the API database")
  end
end

pub fn chat_execution_from_environment(pool :: PoolHandle, database_url :: String,
  dashboard :: Option<QueryExecutor>, listening :: Bool) -> Option<ChatExecutionConfig>!String do
  case Env.get("BIND_CHAT_EXECUTION", "") do
    "" | "0" -> return Ok(None)
    "1" -> ()
    _ -> return Err("BIND_CHAT_EXECUTION must be 0 or 1")
  end
  if !listening do return Err("chat execution requires BIND_CHAT_WS_PORT") end
  let dash = Option.ok_or(dashboard, "chat execution requires the dashboard reader")?
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if !String.starts_with(directory, "/") do return Err("chat execution requires CREDENTIALS_DIRECTORY") end
  let key = credential_file("#{directory}/openrouter_api_key", "provider")?
  if String.length(key) > 1024
    || !Regex.is_match(~r/\A[A-Za-z0-9._~+\/-]+=*\z/, key) do
    return Err("chat provider credential is invalid")
  end
  let fast = configured_route(Fast, "BIND_CHAT_FAST")?
  let strong = configured_route(Strong, "BIND_CHAT_STRONG")?
  let password = credential_file(Env.get("BIND_CHAT_CLICKHOUSE_PASSWORD_FILE",
    "#{directory}/clickhouse_chat_password"), "ClickHouse chat")?
  let reader :: ClickHouseLogReader = %{dash.hot_reader | user: "bind_chat", password: password}
  let cold = case Env.get("BIND_CHAT_LONG_CLICKHOUSE_PASSWORD_FILE", "") do
    "" -> None
    path -> Some(%{reader | user: "bind_chat_long", password: credential_file(path, "ClickHouse chat long")?})
  end
  let executor = start_query_executor(reader, cold)?
  let meter_url = credential_file(Env.get("BIND_CHAT_METER_DATABASE_URL_FILE",
    "#{directory}/chat_meter_database_url"), "meter database")?
  if meter_url == database_url do return Err("chat metering requires its own database credential") end
  let meter = open_chat_meter(pool, meter_url)?
  let dispatch = ChatDispatchConfig { pool: pool, chat_executor: Some(executor), dashboard_executor: Some(dash),
    search_logs: Some(live_search_logs_config(reader)), alert_preview: None, expected_dashboard_head: None,
    # A query lower bound does not prove the retention of the rows it read.
    source_expiry: fn(_scope :: ChatToolScope, _from_ns :: Int) -> Err("query source expiry unavailable") end }
  Ok(Some(ChatExecutionConfig { database_url: database_url, dispatch: dispatch,
    meter_pool: meter, fast: fast, strong: strong }))
end

pub fn configure_chat_turn(config :: ChatExecutionConfig, turn :: ResultTurn) -> ChatTurnConfig!String do
  let (consent, head) = Repo.transaction(config.dispatch.pool, fn(conn :: borrow PgConn) do
    lock_turn(conn, turn)?
    let rows = Pg.query(conn, """
      SELECT processing.enabled, dashboard.head_revision
      FROM public.project_model_processing_read($1::bigint) AS processing
      LEFT JOIN public.dashboards AS dashboard ON dashboard.project_id = $1::bigint
      """, ["#{turn.scope.project_id}"])?
    case rows do
      [row] ->
        let head = String.to_int(Map.get(row, "head_revision"))
        case Map.get(row, "enabled") do
          "t" -> Ok((true, head))
          "f" -> Ok((false, head))
          _ -> Err("chat model processing authority unavailable")
        end
      _ -> Err("chat model processing authority unavailable")
    end
  end)?
  let guard = GuardPolicy { model_processing: consent, target_host: model_host(),
    context: Investigate(0), time_budget_ms: 1000, extra_vendor_prefixes: [] }
  let dispatch = %{config.dispatch | expected_dashboard_head: head}
  Ok(ChatTurnConfig { dispatch: dispatch, meter_pool: config.meter_pool,
    guard: guard, fast: config.fast, strong: config.strong })
end
