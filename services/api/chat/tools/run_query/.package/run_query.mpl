from ChatToolContract import ChatToolCall, ChatToolKind, chat_argument_json
from ChatToolScope import ChatToolScope
from DashboardQueryCompile import DashboardQueryError, prepare_dashboard_query
from DeletionJournal import DeletionDecision
from EventVisibility import EventDeletionJournal
from Ir.AggregateIr import AggregateIr, AggregateKind, decode_aggregate_ir, measure_names
from Kinds.Rows.Rows import RowsSelection
from Logs import ClickHouseLogReader
from QueryTime import QueryTime
from QueryRelation import QueryWindow, ScopedRelation
from QueryAuthority import initial_query_basis, verify_query_basis
from QueryBudget import (
  RunQueryFailure,
  RunQueryReservation,
  query_limited,
  query_scope_denied,
  query_timeout,
  query_unavailable,
  run_query_failure,
  run_query_scan_reservation
)
from QueryExecution import QueryExecutor, QueryScope, ScopedQuery, execute_chat_before
from QueryLogsIr import prepare_chat_logs_ir
from RecordJson import JsonValue, parse_json_value
from QueryProjection import RunQueryOutput, project_run_query
from QuerySql import prepare_chat_sql

fn invalid_ir() -> RunQueryFailure do
  run_query_failure("invalid_query",
    "arguments.ir",
    "Use a supported Query IR with active references in this project.")
end

fn result_aliases(ir :: AggregateIr) -> Map<String, String> do
  let measures = List.flat_map(List.enumerate(measure_names(ir)),
    fn((index, name)) -> [("m#{index}", name), ("pm#{index}", "previous_#{name}")] end)
  let groups = List.flat_map(List.enumerate(ir.group_names),
    fn((index, name)) -> [("g#{index}", name), ("d#{index}", name)] end)
  Map.from_list(measures ++ groups)
end

fn prepare_chat_ir(pool :: PoolHandle,
  scope :: ChatToolScope,
  journal :: EventDeletionJournal,
  raw :: String) -> (ScopedQuery, Map<String, String>, Int)!RunQueryFailure do
  let value = Result.map_err(parse_json_value(raw), fn _ -> invalid_ir() end)?
  case value do
    JsonObject(fields) ->
      if List.contains(fields, ("kind", JsonString("logs"))) do
        let (compiled, until) = Result.map_err(prepare_chat_logs_ir(raw, value, scope, journal),
          fn _ -> invalid_ir() end)?
        return Ok((compiled,
          Map.from_list([("seq", "rec_seq"), ("template", "template_id"), ("event", "event_id")]),
          until))
      end
    _ -> return Err(invalid_ir())
  end
  let ir = Result.map_err(decode_aggregate_ir(raw, scope.cutoff_ns), fn _ -> invalid_ir() end)?
  if ir.timing.window.until_ns > scope.cutoff_ns || ir.timing.window.from_ns < 0 do
    return Err(run_query_failure("invalid_query",
      "arguments.ir.time",
      "Use a time range ending at or before the turn cutoff."))
  end
  case ir.kind do
    AggregateKind.Rows(selection) ->
      if selection.limit > 5000 do
        return Err(query_limited())
      end
    _ -> ()
  end
  # The decoder has already resolved relative bounds at the turn cutoff.
  let anchored = %{ir | relative: false}
  let prepared = Result.map_err(prepare_dashboard_query(pool,
      scope.org_id,
      journal,
      anchored,
      scope.cutoff_ns / 1_000_000),
    fn error -> case error do
      DashboardQueryError.InvalidQuery(_) -> invalid_ir()
      DashboardQueryError.QueryUnavailable -> query_unavailable()
    end end)?
  Ok((%{prepared.query | bucket: None}, result_aliases(ir), ir.timing.window.until_ns))
end

fn execution_failure(reason :: String, deadline_ns :: Int) -> RunQueryFailure do
  if Monotonic.now_nanos() + 1_000_000 >= deadline_ns
    || String.contains(reason, "deadline elapsed") do
    return query_timeout()
  end
  if String.contains(reason, "query budget") do
    return query_limited()
  end
  query_unavailable()
end

## The parent reserves one attempt before dispatch and owns the result ID.
## Only run_query_model_json(result.model) (when present) is eligible for the
## existing redaction guard. The web evidence stays in the result ledger.
pub fn run_query(pool :: PoolHandle,
  executor :: QueryExecutor,
  reservation :: RunQueryReservation,
  invocation :: ChatToolCall,
  result_id :: String) -> RunQueryOutput!RunQueryFailure do
  let start = Monotonic.now_nanos()
  let deadline = Math.min(reservation.deadline_ns, start + 12_000_000_000)
  if start >= deadline do
    return Err(query_timeout())
  end
  let scope = reservation.scope
  let hot = executor.hot_reader
  let valid_cold = case executor.cold_reader do
    Some(reader) -> reader.user == "bind_chat_long"
    None -> true
  end
  if hot.user != "bind_chat"
    || !valid_cold
    || !Regex.is_match(~r/\Ar[1-9][0-9]{0,8}\z/, result_id)
    || scope.turn_id == "" do
    return Err(query_unavailable())
  end
  if invocation.tool != ChatToolKind.RunQuery do
    return Err(run_query_failure("invalid_query",
      "arguments",
      "Use the checked run_query tool call."))
  end
  let (basis, deletion) = Result.map_err(initial_query_basis(pool, scope), query_scope_denied)?
  let (query, aliases, until) = case (chat_argument_json(invocation, "ir"),
    chat_argument_json(invocation, "sql")) do
    (Ok(ir), Err(_)) -> prepare_chat_ir(pool, scope, deletion.journal, ir)?
    (Err(_), Ok(value)) ->
      let sql = Result.map_err(Result.and_then(Json.parse(value),
          fn parsed -> Json.as_string(parsed) end),
        fn _ -> run_query_failure("invalid_query",
          "arguments.sql",
          "Send one logical SQL statement.") end)?
      let compiled = prepare_chat_sql(pool, hot, scope, basis, deletion.journal, sql, deadline)?
      (compiled, Map.new(), scope.cutoff_ns)
    _ -> return Err(run_query_failure("invalid_query",
      "arguments",
      "Send exactly one of ir or sql."))
  end
  Result.map_err(verify_query_basis(pool, scope, basis), query_scope_denied)?
  let execution_scope = QueryScope {
    project_id: scope.project_id,
    registry_snapshot: basis.registry_epoch,
    deletion_epoch: basis.deletion_epoch
  }
  let result = Result.map_err(execute_chat_before(executor, execution_scope, query, deadline),
    fn error -> execution_failure(error, deadline) end)?
  if result.rows > 5000 do
    return Err(query_limited())
  end
  let body = Result.map_err(Json.parse(result.body), fn _ -> query_unavailable() end)?
  let statistics = Result.map_err(Json.object_get(body, "statistics"),
    fn _ -> query_unavailable() end)?
  let scanned = Result.map_err(Result.and_then(Json.object_get(statistics, "rows_read"),
      fn parsed -> Json.as_int(parsed) end),
    fn _ -> query_unavailable() end)?
  if scanned < 0 || scanned > run_query_scan_reservation() do
    return Err(query_limited())
  end
  let duration = (Monotonic.now_nanos() - start) / 1_000_000
  let (web, model) = Result.map_err(project_run_query(result.body,
      result.rows,
      duration,
      result_id,
      query.statement.sql,
      aliases),
    fn _ -> query_limited() end)?
  Result.map_err(verify_query_basis(pool, scope, basis), query_scope_denied)?
  if Monotonic.now_nanos() >= deadline do
    return Err(query_timeout())
  end
  Ok(RunQueryOutput {
    web: web,
    model: model,
    registry_epoch: basis.registry_epoch,
    deletion_epoch: basis.deletion_epoch,
    from_ns: query.from_ns,
    until_ns: until,
    unused_scan_rows: run_query_scan_reservation() - scanned
  })
end
