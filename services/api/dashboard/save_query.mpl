from DashboardQuery.Execution import DashboardQueryError, prepare_dashboard_query
from DashboardReferences import DashboardRegistry, member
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
from QueryExecution import QueryExecutor, QueryScope, ScopedQuery, execute
from QueryRelation import ScopedRelation
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn compile_save_query(pool :: PoolHandle,
  org :: String,
  journal :: EventDeletionJournal,
  value :: JsonValue,
  now_ns :: Int) -> DashboardCompiledQuery!String do
  let body = encode_json_value(value)?
  let ir = decode_aggregate_ir(body, now_ns)?
  case prepare_dashboard_query(pool, org, journal, ir, now_ns / 1_000_000) do
    Ok(plan) ->
      let query = plan.query
      let shape = case ir.kind do
        AggregateKind.Distribution(_) -> DashboardResultShape.DistributionPeriods
        AggregateKind.Rows(_) -> DashboardResultShape.EventRows
        _ -> DashboardResultShape.AggregateRows
      end
      Ok(DashboardCompiledQuery {
        project_id: query.statement.project_id,
        sql: query.statement.sql,
        parameters: query.statement.parameters,
        oldest_event_read_ns: Some(query.from_ns),
        result_shape: shape
      })
    Err(DashboardQueryError.InvalidQuery(reason)) -> Err(reason)
    Err(DashboardQueryError.QueryUnavailable) -> Err("dashboard_save_catalog_unavailable")
  end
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
    fn row -> case (member(row, "is_other"), member(row, "period")) do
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
  let current = List.find(rows, fn row -> member(row, "period") == JsonNumber("0") end)
  case current do
    None -> Ok((NoData, 0))
    Some(row) ->
      case member(row, "histogram") do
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

fn execute_save_query(executor :: Option<QueryExecutor>,
  scope :: QueryScope,
  plan :: DashboardCompiledQuery,
  limits :: DashboardQueryLimits) -> DashboardExecution!String do
  let engine = Option.ok_or(executor, "dashboard readers are unavailable")?
  let oldest = Option.ok_or(plan.oldest_event_read_ns, "dashboard scan bounds are unavailable")?
  let statement = ScopedRelation {
    project_id: plan.project_id,
    sql: plan.sql,
    parameters: plan.parameters
  }
  let result = execute(engine,
    scope,
    ScopedQuery { statement: statement, from_ns: oldest, bucket: None })?
  let data = parse_json_value(result.body)?
  let rows = case member(data, "data") do
    JsonArray(rows) -> rows
    _ -> return Err("dashboard result has no data array")
  end
  let read = case member(member(data, "statistics"), "rows_read") do
    JsonNumber(number) -> Option.ok_or(String.to_int(number), "invalid dashboard rows-read metric")?
    _ -> return Err("missing dashboard rows-read metric")
  end
  if read < 0 || read > limits.max_rows_read || result.rows > limits.max_result_rows do
    return Err("dashboard query exceeded validation limits")
  end
  let (health, groups) = case plan.result_shape do
    DashboardResultShape.AggregateRows -> display_health(rows)?
    DashboardResultShape.DistributionPeriods -> distribution_health(rows)?
    DashboardResultShape.EventRows ->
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
    compile: fn(_registry :: DashboardRegistry,
      value :: JsonValue,
      now_ns :: Int) -> compile_save_query(pool, org, journal, value, now_ns) end,
    execute: fn(plan :: DashboardCompiledQuery,
      limits :: DashboardQueryLimits) -> execute_save_query(executor, scope, plan, limits) end
  }
end
