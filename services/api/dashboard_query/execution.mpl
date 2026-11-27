from DashboardQueryCompile import DashboardQueryError, align_window, prepare_dashboard_query
from DashboardReferences import dashboard_member
from DeletionJournal import read_project_deletions
from Ir.AggregateIr import AggregateIr, AggregateKind, DistributionSelection, FunnelSelection, TimelineSelection, measure_names
from Kinds.Distribution.Compile import DistributionOptions
from Kinds.Entities.Wire import ranked_entity_wire_row
from Kinds.Rows.Rows import RowsDirection, RowsSelection, selection_name
from QueryExecution import QueryExecutor, QueryResult, QueryScope, ScopedQuery, execute, query_bucket
from QueryInspection import query_inspection
from QueryRelation import QueryWindow
from QueryTime import QueryTime
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn unavailable<T>(result :: Result<T, String>) -> Result<T, DashboardQueryError> do
  Result.map_err(result, fn _ -> DashboardQueryError.QueryUnavailable end)
end

fn registry_epoch(pool :: PoolHandle, org_id :: String, project_id :: Int) -> Int!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let project = "#{project_id}"
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [org_id, project])?
      let rows = Pg.query(conn,
        """
      SELECT registry_epoch::text AS epoch
      FROM public.dashboard_save_basis($1::bigint)
      """,
        [project])?
      case rows do
        [row] ->
          case String.to_int(Map.get(row, "epoch")) do
            Some(version) when version > 0 -> Ok(version)
            _ -> Err("registry has no dashboard epoch")
          end
        _ -> Err("registry scope unavailable")
      end
    end)
end

fn grouped_response(ir :: AggregateIr,
  interval :: Option<Int>,
  window :: QueryWindow,
  rows :: Json,
  result :: QueryResult, inspection :: Json) -> String!String do
  let size = if result.rows < 5 do
    result.rows
  else
    5
  end
  let sample = for index in 0..size do
    Json.array_get(rows, index)?
  end
  let encoded_sample = "[" <> String.join(List.map(sample, Json.encode), ",") <> "]"
  let sample_json = Json.parse(encoded_sample)?
  let measure_keys = measure_names(ir)
  let group_keys = ir.group_names
  Ok(Json.encode(json {
    interval_seconds: interval,
    window: json { from_ns: "#{window.from_ns}", until_ns: "#{window.until_ns}" },
    measures: measure_keys,
    group_by: group_keys,
    rows: rows,
    row_count: result.rows,
    sample: sample_json,
    inspection: inspection,
    cache_hit: result.cache_hit,
    queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms,
    expires_at_ms: result.expires_at_ms
  }))
end

fn scalar_values(row :: Json, names :: List<String>, prefix :: String) -> Json!String do
  let entries = for (index, name) in List.enumerate(names) do
    let cell = Json.object_get(row, "#{prefix}#{index}")?
    let value = if Json.is_null(cell) do
      "null"
    else
      Json.encode_string(Json.as_string(cell)?)
    end
    "#{Json.encode_string(name)}:#{value}"
  end
  Json.parse("{" <> String.join(entries, ",") <> "}")
end

fn scalar_response(ir :: AggregateIr, rows :: Json, result :: QueryResult, inspection :: Json) -> String!String do
  if result.rows != 1 do
    return Err("Expected one scalar result row.")
  end
  let row = Json.array_get(rows, 0)?
  let names = measure_names(ir)
  let current = scalar_values(row, names, "m")?
  let time :: QueryTime = ir.timing
  let previous = if time.compare_previous do
    scalar_values(row, names, "pm")?
  else
    Json.parse("null")?
  end
  Ok(Json.encode(json {
    current: current,
    previous: previous,
    inspection: inspection,
    cache_hit: result.cache_hit,
    queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms,
    expires_at_ms: result.expires_at_ms
  }))
end

fn distribution_response(selection :: DistributionSelection,
  compare_previous :: Bool,
  rows :: Json,
  result :: QueryResult, inspection :: Json) -> String!String do
  if result.rows > 2 do
    return Err("Expected at most two distribution periods.")
  end
  let periods = for index in 0..result.rows do
    let row = Json.array_get(rows, index)?
    let period = Json.as_int(Json.object_get(row, "period")?)?
    if period != 0 && !(compare_previous && period == 1) do
      return Err("Unexpected distribution period.")
    end
    (period, row)
  end
  if Set.size(Set.from_list(List.map(periods, Tuple.first))) != result.rows do
    return Err("Unexpected duplicate distribution period.")
  end
  let empty = Json.parse("{\"row_count\":\"0\",\"sample_count\":\"0\",\"missing_count\":\"0\",\"histogram\":[],\"quantiles\":[]}")?
  let current = case List.find(periods, fn((period, _)) -> period == 0 end) do
    Some((_, row)) -> row
    None -> empty
  end
  let previous = if compare_previous do
    case List.find(periods, fn((period, _)) -> period == 1 end) do
      Some((_, row)) -> row
      None -> empty
    end
  else
    Json.parse("null")?
  end
  let options :: DistributionOptions = selection.options
  Ok(Json.encode(json {
    current: current,
    previous: previous,
    percentiles: List.map(options.quantile_bps, fn level -> level / 100 end),
    inspection: inspection,
    cache_hit: result.cache_hit,
    queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms,
    expires_at_ms: result.expires_at_ms
  }))
end

fn rows_response(selection :: RowsSelection, window :: QueryWindow, rows :: Json, result :: QueryResult, inspection :: Json) -> String do
  let direction = case selection.direction do
    RowsDirection.Ascending -> "asc"
    RowsDirection.Descending -> "desc"
  end
  let sort = json { field: selection_name(selection.sort), direction: direction }
  Json.encode(json {
    rows: rows,
    window: json { from_ns: "#{window.from_ns}", until_ns: "#{window.until_ns}" },
    columns: List.map(selection.columns, selection_name),
    sort: sort,
    row_count: result.rows,
    inspection: inspection,
    cache_hit: result.cache_hit,
    queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms,
    expires_at_ms: result.expires_at_ms
  })
end

fn entities_response(ir :: AggregateIr, result :: QueryResult, now_ms :: Int, inspection :: Json) -> String!String do
  let time :: QueryTime = ir.timing
  let bucket = query_bucket(now_ms, 30_000)?
  let window = align_window(time.window, bucket, ir.relative, now_ms)?
  let rows = case dashboard_member(parse_json_value(result.body)?, "data") do
    JsonArray(rows) -> for row in rows do
      ranked_entity_wire_row(row)
    end
    _ -> return Err("dashboard entity ranking has no data array")
  end
  let wire_rows = Json.parse(encode_json_value(JsonArray(rows))?)?
  Ok(Json.encode(json {
    rows: wire_rows,
    measures: measure_names(ir),
    compared: time.compare_previous,
    window: json { from_ns: "#{window.from_ns}", until_ns: "#{window.until_ns}" },
    inspection: inspection,
    cache_hit: result.cache_hit,
    queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms,
    expires_at_ms: result.expires_at_ms
  }))
end

fn encode_rows(rows :: List<Json>) -> Json!String do
  Json.parse("[" <> String.join(List.map(rows, Json.encode), ",") <> "]")
end

fn partition_periods(compare_previous :: Bool, rows :: Json, size :: Int) -> (Json, Json)!String do
  let cells = for index in 0..size do
    let row = Json.array_get(rows, index)?
    let period = Json.as_int(Json.object_get(row, "period")?)?
    if period != 0 && !(compare_previous && period == 1) do
      return Err("unexpected comparison period")
    end
    (period, row)
  end
  let current = encode_rows(for (period, row) in cells when period == 0 do row end)?
  let previous = if compare_previous do
    encode_rows(for (period, row) in cells when period == 1 do row end)?
  else
    Json.parse("null")?
  end
  Ok((current, previous))
end

fn retention_response(compare_previous :: Bool, rows :: Json, result :: QueryResult, inspection :: Json) -> String!String do
  let (current, previous) = partition_periods(compare_previous, rows, result.rows)?
  Ok(Json.encode(json {
    current: current, previous: previous,
    inspection: inspection,
    cache_hit: result.cache_hit, queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms, expires_at_ms: result.expires_at_ms
  }))
end

fn funnel_response(ir :: AggregateIr, funnel :: FunnelSelection, rows :: Json, result :: QueryResult, inspection :: Json) -> String!String do
  let time :: QueryTime = ir.timing
  let (current, previous) = partition_periods(time.compare_previous, rows, result.rows)?
  let names = List.map(funnel.steps, fn step -> step.label end)
  Ok(Json.encode(json {
    current: current, previous: previous, steps: names, group_by: ir.group_names,
    inspection: inspection,
    cache_hit: result.cache_hit, queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms, expires_at_ms: result.expires_at_ms
  }))
end

fn timeline_event_names(pool :: PoolHandle,
  org :: String,
  project :: Int,
  ids :: List<String>) -> Map<String, (String, String)>!String do
  if List.length(ids) == 0 do
    return Ok(Map.new())
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [org, "#{project}"])?
    let rows = Pg.query(conn,
      """
      SELECT storage_id::text AS storage_id, id, name FROM public.registry_event_types
      WHERE project_id = $1::bigint AND storage_id IN (SELECT jsonb_array_elements_text($2::jsonb)::bigint)
      """, ["#{project}", "[" <> String.join(List.map(ids, Json.encode_string), ",") <> "]"])?
    Ok(Map.from_list(List.map(rows, fn row ->
      (Map.get(row, "storage_id"), (Map.get(row, "id"), Map.get(row, "name"))) end)))
  end)
end

fn timeline_response(pool :: PoolHandle,
  org :: String,
  project :: Int,
  ir :: AggregateIr,
  timeline :: TimelineSelection,
  rows :: Json,
  result :: QueryResult,
  now_ms :: Int, inspection :: Json) -> String!String do
  let count = if result.rows < timeline.limit do result.rows else timeline.limit end
  let page = for index in 0..count do
    Json.array_get(rows, index)?
  end
  let ids = for row in page do
    Json.as_string(Json.object_get(row, "event")?)?
  end
  let names = timeline_event_names(pool, org, project, Set.to_list(Set.from_list(ids)))?
  let events = for (row, id) in List.zip(page, ids) do
    let (event, name) = if Map.has_key(names, id) do Map.get(names, id) else (id, "Event #{id}") end
    json {
      event: event, name: name,
      ts_ms: Json.object_get(row, "ts_ms")?, rec_seq: Json.object_get(row, "record_seq")?,
      env: Json.object_get(row, "env")?, service_name: Json.object_get(row, "service")?,
      release: Json.object_get(row, "release")?, severity: Json.object_get(row, "severity")?
    }
  end
  let cursor = if result.rows > timeline.limit do
    let last = Json.array_get(rows, count - 1)?
    json { ts_ms: Json.object_get(last, "ts_ms")?, rec_seq: Json.object_get(last, "record_seq")? }
  else
    Json.parse("null")?
  end
  let time :: QueryTime = ir.timing
  let bucket = query_bucket(now_ms, 30_000)?
  let window = align_window(time.window, bucket, ir.relative, now_ms)?
  let encoded_events = encode_rows(events)?
  Ok(Json.encode(json {
    events: encoded_events, next_cursor: cursor,
    window: json { from_ns: "#{window.from_ns}", until_ns: "#{window.until_ns}" },
    inspection: inspection,
    cache_hit: result.cache_hit, queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms, expires_at_ms: result.expires_at_ms
  }))
end

fn execute_dashboard_plan(executor :: QueryExecutor,
  scope :: QueryScope,
  query :: ScopedQuery,
  relative :: Bool) -> QueryResult!String do
  let attempted = execute(executor, scope, query)
  case attempted do
    Err(reason) when !relative && reason == "query requires the current cache bucket" ->
      # Absolute SQL has no bucket-aligned time bindings to rebuild.
      execute(executor, scope, %{query | bucket: None})
    _ -> attempted
  end
end

pub fn run_dashboard_query(executor :: QueryExecutor,
  pool :: PoolHandle,
  org_id :: String,
  project_id :: Int,
  ir :: AggregateIr,
  now_ms :: Int) -> Result<String, DashboardQueryError> do
  let epoch = unavailable(registry_epoch(pool, org_id, project_id))?
  let deletion = unavailable(read_project_deletions(pool, org_id, project_id))?
  let prepared = prepare_dashboard_query(pool, org_id, deletion.journal, ir, now_ms)?
  let scope = QueryScope {
    project_id: project_id,
    registry_snapshot: epoch,
    deletion_epoch: deletion.epoch
  }
  let result = unavailable(execute_dashboard_plan(executor, scope, prepared.query, ir.relative))?
  let data = unavailable(Json.parse(result.body))?
  let rows = unavailable(Json.object_get(data, "data"))?
  let inspection = query_inspection(prepared.query.statement.sql, result.rows, result.cache_hit)
  let response = case ir.kind do
    AggregateKind.Scalar -> unavailable(scalar_response(ir, rows, result, inspection))?
    AggregateKind.Distribution(selection) ->
      let time :: QueryTime = ir.timing
      unavailable(distribution_response(selection, time.compare_previous, rows, result, inspection))?
    AggregateKind.Rows(selection) -> rows_response(selection, prepared.window, rows, result, inspection)
    AggregateKind.EntityTimeline(timeline) -> unavailable(timeline_response(pool, org_id, project_id,
      ir, timeline, rows, result, now_ms, inspection))?
    AggregateKind.Retention(_) ->
      let time :: QueryTime = ir.timing
      unavailable(retention_response(time.compare_previous, rows, result, inspection))?
    AggregateKind.Funnel(selection) -> unavailable(funnel_response(ir, selection, rows, result, inspection))?
    AggregateKind.Entities(_) -> unavailable(entities_response(ir, result, now_ms, inspection))?
    _ -> unavailable(grouped_response(ir, prepared.interval_seconds, prepared.window, rows, result, inspection))?
  end
  let latest_epoch = unavailable(registry_epoch(pool, org_id, project_id))?
  let latest_deletion = unavailable(read_project_deletions(pool, org_id, project_id))?
  if latest_epoch != epoch || latest_deletion.epoch != deletion.epoch do
    return Err(DashboardQueryError.QueryUnavailable)
  end
  Ok(response)
end
