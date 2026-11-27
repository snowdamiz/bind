from AlertTypes import MetricRule, Window
from AlertBatch.AlertBatch import (
  AlertMetric,
  AlertRead,
  RollupSource,
  compile_rollup_history,
  rollup_source
)
from Catalog.QueryCatalog import read_query_catalog, relation_fields
from DeletionJournal import DeletionDecision, read_project_deletions
from EventVisibility import EventDeletions, read_event_visibility
from HistoricalGrid import HistoricalGrid, pack_history
from Ir.AggregateIr import AggregateIr, AggregateKind, decode_aggregate_ir
from Ir.BreakdownIr import resolve_breakdown_ir
from Ir.ScalarIr import resolve_scalar_ir
from Kinds.Breakdown.Compiler import compile_breakdown_history
from Kinds.Scalar.Scalar import ScalarScope, compile_scalar_history
from Logs import ClickHouseLogReader, scoped_log_request
from MetricBacktest import (
  BacktestError,
  BacktestInput,
  HistoricalSeries,
  HistoricalSeriesRequest,
  HistoricalWindow,
  SeriesShape,
  plan_metric_backtest
)
from MetricRule import MetricRuleSource
from QueryRelation import QueryWindow, RelationSource, ScopedRelation
from RecordJson import JsonValue, parse_json_value

pub type HistorySource do
  Logs
  Events(List<String>)
  Rollup(RollupSource)
end

pub struct HistoryRange do
  project_id :: Int
  source :: HistorySource
  window :: QueryWindow
end

## Proof for this exact source and serving replica, including empty intervals.
## The revision must change across retention, late writes, or visibility and
## registry changes affecting the range, including an invalidation then rebuild.
pub struct HistoryCoverage do
  retained_from_ns :: Int
  complete_until_ns :: Int
  settled_watermark_ns :: Int
  revision :: String
  template_event_counts_current :: Bool
end

pub struct HistoricalRead do
  deletion_epoch :: Int
  series :: List<HistoricalSeries>
end

pub type HistoryError do
  PlanRefused(BacktestError)
  QueryRefused(String)
  AuthorityUnavailable
  ProjectDeleted
  UnverifiedHistory
  AuthorityChanged
  TooManyInstances
  ReadFailed(String)
end

type HistoryQuery do
  Builtin(AlertRead)
  Ir(AggregateIr)
end

fn query_refused(error :: String) -> HistoryError do
  HistoryError.QueryRefused(error)
end

fn read_failed(error :: String) -> HistoryError do
  HistoryError.ReadFailed(error)
end

fn checked_deletion(pool :: PoolHandle,
  org :: String,
  project :: Int) -> DeletionDecision!HistoryError do
  let decision = Result.map_err(read_project_deletions(pool, org, project),
    fn _ -> HistoryError.AuthorityUnavailable end)?
  case decision.journal.deletions do
    EventDeletions.ProjectDeleted -> Err(HistoryError.ProjectDeleted)
    EventDeletions.ExcludeRecords(_) -> Ok(decision)
  end
end

fn covered(range :: HistoryRange,
  require_current_events :: Bool,
  authority :: Fun(HistoryRange) -> Option<HistoryCoverage>) -> HistoryCoverage!HistoryError do
  let proof = Option.ok_or(authority(range), HistoryError.UnverifiedHistory)?
  let lag = case range.source do
    HistorySource.Rollup(RollupSource.EventActors) -> 180_000_000_000
    _ -> 0
  end
  if proof.revision == ""
    || proof.retained_from_ns > range.window.from_ns
    || proof.complete_until_ns < range.window.until_ns
    || proof.settled_watermark_ns < range.window.until_ns
    || proof.settled_watermark_ns - range.window.until_ns < lag
    || (require_current_events && !proof.template_event_counts_current) do
    return Err(HistoryError.UnverifiedHistory)
  end
  Ok(proof)
end

fn has(fields :: List<(String, JsonValue)>, key :: String) -> Bool do
  List.any(fields, fn((name, _)) -> name == key end)
end

fn builtin_read(fields :: List<(String, JsonValue)>,
  delay :: Int,
  plan :: HistoricalSeriesRequest) -> AlertRead!String do
  let builtin = case List.find(fields, fn((key, _)) -> key == "builtin" end) do
    Some((_, JsonValue.JsonString(name))) when name == plan.measure -> name
    _ -> return Err("Historical rollup must name the selected built-in measure.")
  end
  let metric = case builtin do
    "log_count" -> AlertMetric.LogCount
    "error_count" -> AlertMetric.ErrorCount
    "error_rate" -> AlertMetric.ErrorRate
    "event_count" -> AlertMetric.EventCount
    "active_actors" -> AlertMetric.ActiveActors
    _ -> return Err("Unsupported historical rollup.")
  end
  let scope = case List.find(fields, fn((key, _)) -> key == "scope" end) do
    None -> []
    Some((_, JsonValue.JsonObject(entries))) ->
      for (key, value) in entries do
        case value do
          JsonValue.JsonString(text) when key == "env"
            || (key == "service" && builtin != "active_actors") ->
            (key, text)
          _ -> return Err("Unsupported historical rollup filter.")
        end
      end
    _ -> return Err("Invalid historical rollup scope.")
  end
  let groups = case List.find(fields, fn((key, _)) -> key == "group_by" end) do
    None -> []
    Some((_, JsonValue.JsonArray(entries))) ->
      for entry in entries do
        case entry do
          JsonValue.JsonString(name) -> name
          _ -> return Err("Invalid historical rollup dimension.")
        end
      end
    _ -> return Err("Invalid historical rollup dimensions.")
  end
  if List.any(fields, fn((key, _)) -> !List.contains(["builtin", "scope", "group_by"], key) end)
    || (groups == []) != (plan.shape == SeriesShape.Scalar) do
    return Err("Historical rollup must match the planned rule shape.")
  end
  let source_range :: Window = plan.source_range
  Ok(AlertRead {
    key: "",
    metric: metric,
    delay_ns: delay,
    scope: scope,
    groups: groups,
    from_ns: source_range.from_ns,
    horizon_ns: source_range.until_ns
  })
end

fn decode_query(input :: BacktestInput,
  plan :: HistoricalSeriesRequest) -> (HistorySource, HistoryQuery)!HistoryError do
  let raw = Json.encode(plan.query)
  let fields = case Result.map_err(parse_json_value(raw), query_refused)? do
    JsonValue.JsonObject(fields) -> fields
    _ -> return Err(HistoryError.QueryRefused("Expected a closed alert query object."))
  end
  if has(fields, "builtin") do
    let source :: MetricRuleSource = input.source
    let rule :: MetricRule = source.rule
    let read = Result.map_err(builtin_read(fields, rule.delay_ns, plan), query_refused)?
    let source = Result.map_err(rollup_source(read.metric),
      fn reason -> query_refused("#{reason}") end)?
    return Ok((HistorySource.Rollup(source), HistoryQuery.Builtin(read)))
  end
  if has(fields, "time") do
    return Err(HistoryError.QueryRefused("Historical query time comes from the rule."))
  end
  let ir = Result.map_err(decode_aggregate_ir(raw, input.as_of_ns), query_refused)?
  case (ir.kind, plan.shape) do
    (AggregateKind.Scalar, SeriesShape.Scalar) -> ()
    (AggregateKind.Breakdown(options), SeriesShape.Breakdown) ->
      if List.length(ir.groups) != 1 || options.top > 50 || options.other_bucket do
        return Err(HistoryError.QueryRefused("Historical IR requires one breakdown field and at most 50 groups."))
      end
    _ -> return Err(HistoryError.QueryRefused("Historical IR must match the planned scalar or one-field breakdown."))
  end
  let source = if ir.catalog_request.events == [] do
    HistorySource.Logs
  else
    HistorySource.Events(ir.catalog_request.events)
  end
  Ok((source, HistoryQuery.Ir(ir)))
end

fn compile_read(pool :: PoolHandle,
  org :: String,
  decision :: DeletionDecision,
  query :: HistoryQuery,
  plan :: HistoricalSeriesRequest,
  window :: QueryWindow,
  grid :: HistoricalGrid) -> (ScopedRelation, Int)!HistoryError do
  let project = decision.journal.project_id
  let ir = case query do
    HistoryQuery.Ir(ir) -> ir
    HistoryQuery.Builtin(read) ->
      case decision.journal.deletions do
        EventDeletions.ExcludeRecords([]) -> ()
        _ -> return Err(HistoryError.UnverifiedHistory)
      end
      let relation = Result.map_err(compile_rollup_history(project, read, grid), query_refused)?
      return Ok((relation, plan.max_instances))
  end
  let catalog = Result.map_err(read_query_catalog(pool, org, project, ir.catalog_request),
    query_refused)?
  let fields = Result.map_err(relation_fields(catalog), query_refused)?
  let relation_source = if catalog.event_ids == [] do
    RelationSource.LogRows
  else
    let snapshot = Result.map_err(read_event_visibility(pool, org, project),
      fn _ -> HistoryError.AuthorityUnavailable end)?
    RelationSource.EventRows(snapshot, catalog.event_ids)
  end
  let scope = ScalarScope {
    project_id: project,
    window: window,
    source: relation_source,
    journal: decision.journal,
    fields: fields
  }
  let result = case ir.kind do
    AggregateKind.Scalar ->
      let query = Result.map_err(resolve_scalar_ir(ir, fields), query_refused)?
      (Result.map_err(compile_scalar_history(scope, query, grid, plan.measure), query_refused)?, 1)
    AggregateKind.Breakdown(options) ->
      let spec = Result.map_err(resolve_breakdown_ir(ir, options, fields), query_refused)?
      (Result.map_err(compile_breakdown_history(scope, spec, grid, plan.measure), query_refused)?,
        spec.top)
    _ -> return Err(HistoryError.QueryRefused("Unsupported historical IR."))
  end
  Ok(result)
end

fn fetch(reader :: ClickHouseLogReader, relation :: ScopedRelation) -> Json!String do
  let binding_bytes = List.reduce(relation.parameters,
    0,
    fn size, binding -> size
      + Bytes.length(Bytes.from_utf8(binding.name))
      + Bytes.length(Bytes.from_utf8(binding.value))
      + 2 end)
  if List.length(relation.parameters) > 512
    || binding_bytes > 12_288
    || Bytes.length(Bytes.from_utf8(relation.sql)) > 196_608 do
    return Err("Historical statement exceeds its binding budget.")
  end
  let request = scoped_log_request(reader, relation.project_id, 2000, 8_388_608)
    |> Http.query("default_format", "JSONCompact")
    |> Http.body(relation.sql)
  let request = List.reduce(relation.parameters,
    request,
    fn handle, binding -> Http.query(handle, binding.name, binding.value) end)
  let response = Result.map_err(Http.send(request),
    fn _ -> "Historical query transport or response limit failed." end)?
  if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
    return Err("Historical query failed: HTTP #{response.status}.")
  end
  let document = Json.parse(response.body)?
  case Json.object_get(document, "exception") do
    Ok(_) -> return Err("ClickHouse reported a historical query exception.")
    Err(_) -> ()
  end
  let metadata = Json.object_get(document, "meta")?
  if Json.array_length(metadata)? != 1
    || Json.as_string(Json.object_get(Json.array_get(metadata, 0)?, "name")?)? != "history" do
    return Err("Invalid historical result columns.")
  end
  let data = Json.object_get(document, "data")?
  let statistics = Json.object_get(document, "statistics")?
  let rows_read = integer(Json.object_get(statistics, "rows_read")?)?
  if rows_read < 0
    || rows_read > 50_000_000
    || integer(Json.object_get(document, "rows")?)? != 1
    || Json.array_length(data)? != 1 do
    return Err("Incomplete historical response or read budget exceeded.")
  end
  let row = Json.array_get(data, 0)?
  if Json.array_length(row)? != 1 do
    return Err("Invalid historical result columns.")
  end
  Json.array_get(row, 0)
end

fn integer(cell :: Json) -> Int!String do
  let token = case Json.as_string(cell) do
    Ok(value) -> value
    Err(_) -> Json.encode(cell)
  end
  Option.ok_or(String.to_int(token), "Invalid historical integer.")
end

fn number(cell :: Json) -> Option<Float>!String do
  if Json.is_null(cell) do
    return Ok(None)
  end
  let value = Option.ok_or(String.to_float(Json.as_string(cell)?), "Invalid historical measure.")?
  if !(value - value == 0.0) do
    return Err("Nonfinite historical measure.")
  end
  Ok(Some(value))
end

fn cell_value(values :: Map<(Int, Int), Option<Float>>, position :: (Int, Int)) -> Option<Float> do
  if Map.has_key(values, position) do
    Map.get(values, position)
  else
    None
  end
end

fn decode_instance(instance :: Json, plan :: HistoricalSeriesRequest) -> HistoricalSeries!String do
  let key = Json.as_string(Json.array_get(instance, 0)?)?
  let cells = Json.array_get(instance, 1)?
  let count = Json.array_length(cells)?
  let periods = if plan.comparison_offset_ns == None do
    1
  else
    2
  end
  if Json.array_length(instance)? != 2
    || Bytes.length(Bytes.from_utf8(key)) > 1024
    || (plan.shape == SeriesShape.Scalar && key != "")
    || (plan.shape == SeriesShape.Breakdown && key == "")
    || count < 1
    || count > plan.window_count * periods do
    return Err("Invalid historical instance.")
  end
  let samples = for index in 0..count do
    let cell = Json.array_get(cells, index)?
    let slot = integer(Json.array_get(cell, 0)?)?
    let period = integer(Json.array_get(cell, 1)?)?
    if Json.array_length(cell)? != 3
      || slot < 0
      || slot >= plan.window_count
      || period < 0
      || period >= periods do
      return Err("Invalid historical sample position.")
    end
    (slot, period, number(Json.array_get(cell, 2)?)?)
  end
  let values = Map.from_list(List.map(samples,
    fn((slot, period, value)) -> ((slot, period), value) end))
  if Map.size(values) != count do
    return Err("Duplicate historical sample.")
  end
  let slots = Set.from_list(List.map(samples, fn((slot, _, _)) -> slot end))
  let windows = for slot in 0..plan.window_count when Set.contains(slots, slot) do
    let current = cell_value(values, (slot, 0))
    let previous = cell_value(values, (slot, 1))
    HistoricalWindow {
      horizon_ns: plan.first_horizon_ns + slot * plan.cadence_ns,
      current: current,
      previous: previous
    }
  end
  Ok(HistoricalSeries { instance_key: key, windows: windows })
end

fn decode(data :: Json,
  plan :: HistoricalSeriesRequest,
  max_instances :: Int) -> List<HistoricalSeries>!HistoryError do
  let count = Result.map_err(Json.array_length(data), read_failed)?
  if count > max_instances do
    return Err(HistoryError.TooManyInstances)
  end
  let series = for index in 0..count do
    let row = Result.map_err(Json.array_get(data, index), read_failed)?
    Result.map_err(decode_instance(row, plan), read_failed)?
  end
  if Set.size(Set.from_list(List.map(series, fn instance -> instance.instance_key end))) != count do
    return Err(HistoryError.ReadFailed("Duplicate historical instance."))
  end
  Ok(List.sort(series,
    fn(a :: HistoricalSeries, b :: HistoricalSeries) do
      if a.instance_key == b.instance_key do
        0
      else if a.instance_key < b.instance_key do
        -1
      else
        1
      end
    end))
end

## The authorized project and organization come from the private caller. The
## coverage supplier is trusted and must attest to the reader's serving replica.
pub fn read_metric_history(reader :: ClickHouseLogReader,
  pool :: PoolHandle,
  org :: String,
  project :: Int,
  input :: BacktestInput,
  authority :: Fun(HistoryRange) -> Option<HistoryCoverage>) -> HistoricalRead!HistoryError do
  let plan = Result.map_err(plan_metric_backtest(input),
    fn reason -> HistoryError.PlanRefused(reason) end)?
  let source_range :: Window = plan.source_range
  if source_range.from_ns < 0 do
    return Err(HistoryError.UnverifiedHistory)
  end
  if reader.user == ""
    || reader.endpoint == ""
    || String.contains(reader.endpoint, "?")
    || String.contains(reader.endpoint, "#") do
    return Err(HistoryError.AuthorityUnavailable)
  end
  let window = QueryWindow { from_ns: source_range.from_ns, until_ns: source_range.until_ns }
  let grid = HistoricalGrid {
    first_horizon_ns: plan.first_horizon_ns,
    cadence_ns: plan.cadence_ns,
    window_ns: plan.window_ns,
    window_count: plan.window_count,
    comparison_offset_ns: plan.comparison_offset_ns
  }
  let (source, query) = decode_query(input, plan)?
  let range = HistoryRange { project_id: project, source: source, window: window }
  let require_current_events = case query do
    HistoryQuery.Builtin(read) ->
      case read.metric do
        AlertMetric.EventCount -> true
        _ -> false
      end
    _ -> false
  end
  let before = checked_deletion(pool, org, project)?
  let proof = covered(range, require_current_events, authority)?
  let (statement, max_instances) = compile_read(pool, org, before, query, plan, window, grid)?
  let data = Result.map_err(fetch(reader, pack_history(statement, max_instances)), read_failed)?
  let series = decode(data, plan, max_instances)?
  let latest = covered(range, require_current_events, authority)?
  let final_deletion = checked_deletion(pool, org, project)?
  if before.epoch != final_deletion.epoch || proof.revision != latest.revision do
    return Err(HistoryError.AuthorityChanged)
  end
  Ok(HistoricalRead { deletion_epoch: final_deletion.epoch, series: series })
end
