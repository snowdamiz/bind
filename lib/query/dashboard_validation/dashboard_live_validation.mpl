from Catalog.QueryCatalog import CatalogRequest
from DashboardQueryCompile import DashboardQueryError, prepare_scoped_dashboard_query
from DashboardReferences import DashboardRegistry, dashboard_member
from DashboardRegistrySource import read_dashboard_registry
from DashboardValidation import (
  DashboardCompiledQuery,
  DashboardDataHealth,
  DashboardExecution,
  DashboardQueryLimits,
  DashboardResultShape,
  DashboardValidation
)
from EventVisibility import EventDeletionJournal
from Ir.AggregateIr import AggregateKind, decode_aggregate_ir
from Kinds.Entities.Wire import ranked_entity_wire_row
from Kinds.Logs.ScopedLogs import ScopedLogOrder, compile_logs, decode_scoped_logs_page
from Logs import LogsPage, LogsQuery
from LogsInput import decode_saved_logs_query
from Kinds.Logs.Wire import log_row_json
from QueryExecution import QueryExecutor, QueryResult, QueryScope, ScopedQuery, execute, execute_before, execute_chat_before
from QueryRelation import QueryWindow, ScopedRelation
from QueryTime import QueryTime
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn compile_live_logs(journal :: EventDeletionJournal, value :: JsonValue,
  now_ns :: Int, fixed_cutoff :: Bool) -> (DashboardCompiledQuery, List<String>)!String do
  let query :: LogsQuery = decode_saved_logs_query(encode_json_value(value)?, now_ns)?
  if fixed_cutoff && query.until_ns > now_ns do
    return Err("query window extends past the run cutoff")
  end
  let plan = compile_logs(journal.project_id, journal, query, ScopedLogOrder.History)?
  Ok((DashboardCompiledQuery {
    project_id: plan.project_id,
    sql: plan.sql,
    parameters: plan.parameters,
    oldest_event_read_ns: Some(query.from_ns),
    result_shape: DashboardResultShape.LogPage(query.limit)
  }, []))
end

## Fixed-cutoff evidence uses the caller's authorized read snapshot.
pub fn compile_scoped_live_query(conn :: borrow PgConn,
  journal :: EventDeletionJournal,
  value :: JsonValue,
  now_ns :: Int,
  fixed_cutoff :: Bool) -> (DashboardCompiledQuery, List<String>)!String do
  if dashboard_member(value, "kind") == JsonString("logs") do
    return compile_live_logs(journal, value, now_ns, fixed_cutoff)
  end
  let body = encode_json_value(value)?
  let decoded = decode_aggregate_ir(body, now_ns)?
  let timing :: QueryTime = decoded.timing
  let window :: QueryWindow = timing.window
  if fixed_cutoff && window.until_ns > now_ns do
    return Err("query window extends past the run cutoff")
  end
  let ir = if fixed_cutoff do %{decoded | relative: false} else decoded end
  case prepare_scoped_dashboard_query(conn, journal, ir, now_ns / 1_000_000) do
    Ok(plan) ->
      let query = plan.query
      let catalog :: CatalogRequest = ir.catalog_request
      let shape = case ir.kind do
        AggregateKind.Distribution(_) -> DashboardResultShape.DistributionPeriods
        AggregateKind.Retention(_) -> DashboardResultShape.RetentionPeriods
        AggregateKind.Funnel(_) -> DashboardResultShape.FunnelPeriods
        AggregateKind.Rows(_) -> DashboardResultShape.EventRows
        AggregateKind.Entities(_) -> DashboardResultShape.EntityRanking
        AggregateKind.EntityTimeline(timeline) -> DashboardResultShape.TimelinePage(timeline.limit)
        _ -> DashboardResultShape.AggregateRows
      end
      Ok((DashboardCompiledQuery {
        project_id: query.statement.project_id,
        sql: query.statement.sql,
        parameters: query.statement.parameters,
        oldest_event_read_ns: Some(query.from_ns),
        result_shape: shape
      }, catalog.fields))
    Err(DashboardQueryError.InvalidQuery(reason)) -> Err(reason)
    Err(DashboardQueryError.QueryUnavailable) -> Err("dashboard_save_catalog_unavailable")
  end
end

pub fn compile_live_query(pool :: PoolHandle,
  org :: String,
  journal :: EventDeletionJournal,
  value :: JsonValue,
  now_ns :: Int,
  fixed_cutoff :: Bool) -> (DashboardCompiledQuery, List<String>)!String do
  if dashboard_member(value, "kind") == JsonString("logs") do
    return compile_live_logs(journal, value, now_ns, fixed_cutoff)
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [org, "#{journal.project_id}"])?
    compile_scoped_live_query(conn, journal, value, now_ns, fixed_cutoff)
  end)
end

fn numeric_cell(value :: JsonValue) -> Option<Float>!String do
  let text = case value do
    JsonNull -> return Ok(None)
    JsonNumber(value) -> value
    JsonString(value) -> value
    _ -> return Err("unexpected dashboard measure type")
  end
  case String.to_float(text) do
    Some(value) when value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308 ->
      Ok(Some(value))
    _ -> Err("invalid numeric dashboard measure")
  end
end

fn display_health(rows :: List<JsonValue>) -> (DashboardDataHealth, Int)!String do
  let current = List.filter(rows,
    fn row -> case (dashboard_member(row, "is_other"), dashboard_member(row, "period")) do
      (JsonBool(_), JsonNumber("1")) -> false
      _ -> true
    end end)
  let measured = for row in current do
    let fields = case row do
      JsonObject(fields) -> fields
      _ -> return Err("unexpected dashboard row shape")
    end
    let cells = List.filter(fields, fn((name, _)) -> Regex.is_match(~r/\Ap?m[0-9]+\z/, name) end)
    if List.length(cells) == 0 do
      return Err("dashboard row has no measure columns")
    end
    let group_fields = List.filter(fields,
      fn((name, _)) -> name == "is_other" || Regex.is_match(~r/\A[gd][0-9]+\z/, name) end)
    let group = encode_json_value(JsonObject(group_fields))?
    let values = for (_, cell) in cells do
      numeric_cell(cell)?
    end
    (group, values)
  end
  let values = List.flatten(List.map(measured, fn entry -> Tuple.second(entry) end))
  let health = if List.any(values, fn cell -> cell != None && cell != Some(0.0) end) do
    HasData
  else if List.any(values, fn cell -> cell != None end) do
    AllZero
  else
    NoData
  end
  Ok((health, Set.size(Set.from_list(List.map(measured, fn entry -> Tuple.first(entry) end)))))
end

fn distribution_health(rows :: List<JsonValue>) -> (DashboardDataHealth, Int)!String do
  let current = List.find(rows, fn row -> dashboard_member(row, "period") == JsonNumber("0") end)
  case current do
    None -> Ok((NoData, 0))
    Some(row) ->
      case dashboard_member(row, "histogram") do
        JsonArray([]) -> Ok((NoData, 0))
        JsonArray(buckets) ->
          let zero = for bucket in buckets do
            case bucket do
              JsonArray([lower, upper, _]) ->
                numeric_cell(lower)? == Some(0.0) && numeric_cell(upper)? == Some(0.0)
              _ -> return Err("unexpected histogram bucket shape")
            end
          end
          if List.all(zero, fn value -> value end) do
            Ok((AllZero, 1))
          else
            Ok((HasData, 1))
          end
        _ -> Err("dashboard distribution has no histogram")
      end
  end
end

fn retention_health(rows :: List<JsonValue>) -> (DashboardDataHealth, Int)!String do
  let current = List.filter(rows, fn row -> dashboard_member(row, "period") == JsonNumber("0") end)
  let cohorts = for row in current do
    let size = numeric_cell(dashboard_member(row, "cohort_size"))?
    case (size, dashboard_member(row, "cohort_start")) do
      (Some(size), JsonString(label)) when size > 0.0 -> label
      _ -> return Err("dashboard retention has an invalid cohort")
    end
  end
  let count = Set.size(Set.from_list(cohorts))
  if count == 0 do Ok((NoData, 0)) else Ok((HasData, count)) end
end

fn funnel_health(rows :: List<JsonValue>) -> (DashboardDataHealth, Int)!String do
  let entries = List.filter(rows, fn row ->
    dashboard_member(row, "period") == JsonNumber("0") && dashboard_member(row, "step") == JsonNumber("1") end)
  let counts = for row in entries do numeric_cell(dashboard_member(row, "entities"))? end
  let groups = List.length(List.filter(counts, fn count ->
    case count do
      Some(value) -> value > 0.0
      None -> false
    end
  end))
  if groups == 0 do Ok((NoData, 0)) else Ok((HasData, groups)) end
end

# PostgreSQL JSONB cannot represent a NUL. Evidence is a display preview.
fn stored_preview(row :: JsonValue, zero :: String) -> JsonValue do
  case row do
    JsonObject(fields) ->
      JsonObject(List.map(fields, fn((name, value)) ->
        case value do
          JsonString(text) -> (name, JsonString(String.replace(text, zero, "␀")))
          _ -> (name, value)
        end
      end))
    _ -> row
  end
end

fn scoped_live_query(plan :: DashboardCompiledQuery) -> ScopedQuery!String do
  let oldest = Option.ok_or(plan.oldest_event_read_ns, "dashboard scan bounds are unavailable")?
  let statement = ScopedRelation {
    project_id: plan.project_id,
    sql: plan.sql,
    parameters: plan.parameters
  }
  Ok(ScopedQuery { statement: statement, from_ns: oldest, bucket: None })
end

pub fn execute_live_query(executor :: QueryExecutor,
  scope :: QueryScope,
  plan :: DashboardCompiledQuery,
  limits :: DashboardQueryLimits,
  deadline_ns :: Option<Int>) -> DashboardExecution!String do
  let query = scoped_live_query(plan)?
  let result = case deadline_ns do
    Some(deadline) -> execute_before(executor, scope, query, deadline)?
    None -> execute(executor, scope, query)?
  end
  decode_live_result(plan, limits, result)
end

pub fn execute_live_chat_query(executor :: QueryExecutor, scope :: QueryScope,
  plan :: DashboardCompiledQuery, limits :: DashboardQueryLimits, deadline_ns :: Int) -> DashboardExecution!String do
  let query = scoped_live_query(plan)?
  let result = execute_chat_before(executor, scope, query, deadline_ns)?
  decode_live_result(plan, limits, result)
end

fn decode_live_result(plan :: DashboardCompiledQuery, limits :: DashboardQueryLimits,
  result :: QueryResult) -> DashboardExecution!String do
  let data = parse_json_value(result.body)?
  let rows = case plan.result_shape do
    DashboardResultShape.LogPage(limit) ->
      let page :: LogsPage = decode_scoped_logs_page(result.body, limit)?
      let zero = Bytes.to_utf8(Bytes.from_hex("00")?)?
      for row in page.rows do
        stored_preview(parse_json_value(log_row_json(row))?, zero)
      end
    DashboardResultShape.TimelinePage(limit) ->
      case dashboard_member(data, "data") do
        JsonArray(rows) ->
          let zero = Bytes.to_utf8(Bytes.from_hex("00")?)?
          List.map(List.take(rows, limit), fn row -> stored_preview(row, zero) end)
        _ -> return Err("dashboard timeline result has no data array")
      end
    DashboardResultShape.EntityRanking ->
      case dashboard_member(data, "data") do
        JsonArray(rows) ->
          let zero = Bytes.to_utf8(Bytes.from_hex("00")?)?
          for row in rows do
            stored_preview(ranked_entity_wire_row(row), zero)
          end
        _ -> return Err("dashboard entity ranking has no data array")
      end
    _ ->
      case dashboard_member(data, "data") do
        JsonArray(rows) -> rows
        _ -> return Err("dashboard result has no data array")
      end
  end
  let read = case dashboard_member(dashboard_member(data, "statistics"), "rows_read") do
    JsonNumber(number) -> Option.ok_or(String.to_int(number), "invalid dashboard rows-read metric")?
    _ -> return Err("missing dashboard rows-read metric")
  end
  if read < 0 || read > limits.max_rows_read || result.rows > limits.max_result_rows do
    return Err("dashboard query exceeded validation limits")
  end
  let (health, groups) = case plan.result_shape do
    DashboardResultShape.AggregateRows -> display_health(rows)?
    DashboardResultShape.DistributionPeriods -> distribution_health(rows)?
    DashboardResultShape.RetentionPeriods -> retention_health(rows)?
    DashboardResultShape.FunnelPeriods -> funnel_health(rows)?
    _ ->
      if List.length(rows) > 0 do
        (HasData, List.length(rows))
      else
        (NoData, 0)
      end
  end
  Ok(DashboardExecution {
    duration_ms: result.age_ms,
    rows_read: read,
    rows: rows,
    health: health,
    group_count: groups
  })
end

pub fn dashboard_save_dependencies(pool :: PoolHandle,
  org :: String,
  journal :: EventDeletionJournal,
  scope :: QueryScope,
  executor :: Option<QueryExecutor>) -> DashboardValidation do
  DashboardValidation {
    load_registry: fn project -> read_dashboard_registry(pool, org, project) end,
    compile: fn(_registry :: DashboardRegistry, value :: JsonValue, now_ns :: Int) do
      let (plan, _) = compile_live_query(pool, org, journal, value, now_ns, false)?
      Ok(plan)
    end,
    execute: fn(plan :: DashboardCompiledQuery,
      limits :: DashboardQueryLimits) do
        let engine = Option.ok_or(executor, "dashboard readers are unavailable")?
        execute_live_query(engine, scope, plan, limits, None)
      end
  }
end
