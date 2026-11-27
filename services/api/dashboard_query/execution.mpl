from Catalog.QueryCatalog import (
  QueryEntityRef,
  read_query_catalog,
  read_registered_query_entity,
  read_shared_query_entity,
  relation_fields
)
from Catalog.StorageHistory import EntityColumn
from DashboardReferences import member
from DeletionJournal import read_project_deletions
from EventVisibility import EventDeletionJournal, read_event_visibility
from Ir.AggregateIr import (
  AggregateIr,
  AggregateKind,
  BreakdownOptions,
  DistributionSelection,
  EntityRanking,
  FunnelSelection,
  RetentionSelection,
  TimelineSelection,
  measure_names,
  resolve_series_ir
)
from Ir.BreakdownIr import breakdown_column, resolve_breakdown_ir, resolve_event_filters, resolve_predicates
from Ir.EntitiesIr import resolve_entity_measures
from Ir.ScalarIr import resolve_scalar_ir
from Kinds.Breakdown.Compiler import (
  CompiledBreakdown,
  compile_breakdown_periods,
  previous_query_start
)
from Kinds.Distribution.Compile import DistributionQuerySpec, compile_distribution_query
from Kinds.Entities.Entities import (
  EntitiesSpec,
  EntitiesTarget,
  EntityEventBinding,
  EntitySlot,
  ResolvedEntity,
  compile_entities_options
)
from Kinds.Entities.Wire import ranked_entity_wire_row
from Kinds.EntityTimeline.Compiler import (
  TimelineEntity,
  TimelinePage,
  TimelinePageIdentity,
  compile_timeline_page
)
from Kinds.Funnel.Compiler import FunnelEntityColumn, FunnelSpec, FunnelStep, FunnelStepSpec, compile_funnel_periods
from Kinds.Retention.Retention import RetentionEntityRef, RetentionQuerySpec, RetentionReturn, compile_retention_periods
from Kinds.Rows.Rows import RowsDirection, RowsSelection, RowsSelectionScope, compile_rows_selection, selection_name
from Kinds.Scalar.Scalar import ScalarScope, compile_scalar_relation
from Kinds.Series.Series import SeriesInterval, compile_series
from QueryExecution import (
  QueryBucket,
  QueryExecutor,
  QueryResult,
  QueryScope,
  ScopedQuery,
  execute,
  query_bucket
)
from QueryInspection import query_inspection
from QueryRelation import (
  QueryWindow, RelationSource, ResolvedReadField, ScopedRelation, compile_project_events_relation, compile_relation
)
from QueryTime import QueryTime
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub type DashboardQueryError do
  InvalidQuery(String)
  QueryUnavailable
end

fn unavailable<T>(result :: Result<T, String>) -> Result<T, DashboardQueryError> do
  Result.map_err(result, fn _ -> DashboardQueryError.QueryUnavailable end)
end

fn invalid<T>(result :: Result<T, String>) -> Result<T, DashboardQueryError> do
  Result.map_err(result, fn error -> DashboardQueryError.InvalidQuery(error) end)
end

fn catalog_error(error :: String) -> DashboardQueryError do
  if String.starts_with(error, "registry reference ")
    || String.starts_with(error, "registry field ") || String.starts_with(error, "registry entity ") do
    DashboardQueryError.InvalidQuery("Use an active registry reference from the selected project and event source.")
  else
    DashboardQueryError.QueryUnavailable
  end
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

pub struct PreparedQuery do
  query :: ScopedQuery
  interval_seconds :: Option<Int>
  window :: QueryWindow
end

fn align_window(window :: QueryWindow,
  bucket :: QueryBucket,
  relative :: Bool,
  now_ms :: Int) -> QueryWindow!String do
  if !relative do
    return Ok(window)
  end
  let shift_ns = (now_ms - bucket.start_ms) * 1_000_000
  if window.from_ns < -9_223_372_036_854_775_808 + shift_ns do
    return Err("Aligned query time starts outside the nanosecond range.")
  end
  Ok(%{window | from_ns: window.from_ns - shift_ns, until_ns: window.until_ns - shift_ns})
end

fn oldest_scan(window :: QueryWindow, compare_previous :: Bool) -> Int do
  if compare_previous do
    window.from_ns - (window.until_ns - window.from_ns)
  else
    window.from_ns
  end
end

fn prepare_series(ir :: AggregateIr,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let time :: QueryTime = ir.timing
  let query = invalid(resolve_series_ir(ir, fields, time))?
  let initial = invalid(compile_series(journal.project_id, source, journal, fields, query))?
  let bucket = unavailable(query_bucket(now_ms, initial.interval_seconds * 1000))?
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let series = if ir.relative do
    let stable = %{query |
      window: window,
      interval: SeriesInterval.Seconds(initial.interval_seconds)
    }
    invalid(compile_series(journal.project_id, source, journal, fields, stable))?
  else
    initial
  end
  let statement = ScopedRelation {
    project_id: series.project_id,
    sql: series.sql,
    parameters: series.parameters
  }
  let from_ns = oldest_scan(window, time.compare_previous)
  Ok(PreparedQuery {
    query: ScopedQuery { statement: statement, from_ns: from_ns, bucket: Some(bucket) },
    interval_seconds: Some(series.interval_seconds),
    window: window
  })
end

fn prepare_scalar(ir :: AggregateIr,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let time :: QueryTime = ir.timing
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let query = invalid(resolve_scalar_ir(ir, fields))?
  let scope = ScalarScope {
    project_id: journal.project_id,
    window: window,
    source: source,
    journal: journal,
    fields: fields
  }
  let statement = invalid(compile_scalar_relation(scope, query))?
  let from_ns = oldest_scan(window, time.compare_previous)
  Ok(PreparedQuery {
    query: ScopedQuery { statement: statement, from_ns: from_ns, bucket: Some(bucket) },
    interval_seconds: None,
    window: window
  })
end

fn prepare_breakdown(ir :: AggregateIr,
  options :: BreakdownOptions,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let time :: QueryTime = ir.timing
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let spec = invalid(resolve_breakdown_ir(ir, options, fields))?
  let compiled :: CompiledBreakdown = invalid(compile_breakdown_periods(journal.project_id,
    window, time.compare_previous, source, journal, fields, spec))?
  Ok(PreparedQuery {
    query: ScopedQuery {
      statement: compiled.statement, from_ns: compiled.from_ns, bucket: Some(bucket)
    },
    interval_seconds: None,
    window: window
  })
end

fn prepare_distribution(ir :: AggregateIr,
  selection :: DistributionSelection,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let time :: QueryTime = ir.timing
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let filters = invalid(resolve_event_filters(ir, fields))?
  let spec = DistributionQuerySpec {
    field_id: selection.field_id, options: selection.options, filters: filters,
    compare_previous: time.compare_previous
  }
  let (statement, from_ns) = invalid(compile_distribution_query(journal.project_id,
    window, source, journal, fields, spec))?
  Ok(PreparedQuery {
    query: ScopedQuery { statement: statement, from_ns: from_ns, bucket: Some(bucket) },
    interval_seconds: None,
    window: window
  })
end

fn prepare_rows(ir :: AggregateIr,
  selection :: RowsSelection,
  scope :: RowsSelectionScope,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let window = invalid(align_window(scope.window, bucket, ir.relative, now_ms))?
  let filters = invalid(resolve_event_filters(ir, scope.fields))?
  let statement = invalid(compile_rows_selection(%{scope | window: window}, selection, filters))?
  Ok(PreparedQuery {
    query: ScopedQuery { statement: statement, from_ns: window.from_ns, bucket: Some(bucket) },
    interval_seconds: None,
    window: window
  })
end

fn prepare_retention(pool :: PoolHandle,
  org :: String,
  ir :: AggregateIr,
  selection :: RetentionSelection,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let (visibility, ids) = case source do
    RelationSource.EventRows(snapshot, ids) -> (snapshot, ids)
    _ -> return Err(DashboardQueryError.InvalidQuery("Retention requires an event source."))
  end
  let events = ir.catalog_request.events
  let storage_ids = Map.from_list(List.zip(events, ids))
  let returning = case selection.return_events do
    None -> RetentionReturn.AnySourceEvent
    Some(refs) -> RetentionReturn.SelectedEvents(List.map(refs, fn ref -> Map.get(storage_ids, ref) end))
  end
  let participating = Set.to_list(Set.from_list([selection.cohort_event] ++ Option.unwrap_or(selection.return_events, events)))
  let binding = Result.map_err(read_shared_query_entity(pool, org, journal.project_id, participating, selection.identity),
    catalog_error)?
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let time :: QueryTime = ir.timing
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let query = RetentionQuerySpec {
    source_event_ids: ids,
    read_window: window,
    cohort_until_ns: window.until_ns,
    cohort_event_id: Map.get(storage_ids, selection.cohort_event),
    cohort_filters: invalid(resolve_predicates(selection.cohort_filters, fields))?,
    return_events: returning,
    return_filters: invalid(resolve_predicates(selection.return_filters, fields))?,
    filters: invalid(resolve_event_filters(ir, fields))?,
    entity: RetentionEntityRef.Registered(binding),
    period: selection.period,
    periods_shown: selection.periods
  }
  let (statement, from_ns) = invalid(compile_retention_periods(journal.project_id, visibility, journal,
    fields, query, time.compare_previous))?
  Ok(PreparedQuery {
    query: ScopedQuery { statement: statement, from_ns: from_ns, bucket: Some(bucket) },
    interval_seconds: None,
    window: window
  })
end

fn prepare_funnel(pool :: PoolHandle,
  org :: String,
  ir :: AggregateIr,
  selection :: FunnelSelection,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let ids = case source do
    RelationSource.EventRows(_, ids) -> ids
    _ -> return Err(DashboardQueryError.InvalidQuery("Funnels require an event source."))
  end
  let storage_ids = Map.from_list(List.zip(ir.catalog_request.events, ids))
  let participating = Set.to_list(Set.from_list(List.map(selection.steps, fn step -> step.event end)))
  let binding = Result.map_err(read_shared_query_entity(pool, org, journal.project_id, participating, selection.identity),
    catalog_error)?
  let column = case binding.column do
    EntityColumn.ActorColumn -> FunnelEntityColumn.Actor
    EntityColumn.AccountColumn -> FunnelEntityColumn.Account
  end
  let steps = for step in selection.steps do
    FunnelStepSpec {
      binding: FunnelStep { event_id: Map.get(storage_ids, step.event), entity_id: binding.id, entity_column: column },
      where_filters: invalid(resolve_predicates(step.filters, fields))?
    }
  end
  let group = case ir.groups do
    [group] -> Some(breakdown_column(group))
    _ -> None
  end
  let spec = FunnelSpec {
    window: selection.window,
    steps: steps,
    filters: invalid(resolve_event_filters(ir, fields))?,
    group_by: group
  }
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let time :: QueryTime = ir.timing
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let (statement, from_ns) = invalid(compile_funnel_periods(journal.project_id, window, source, journal,
    fields, spec, time.compare_previous))?
  Ok(PreparedQuery {
    query: ScopedQuery { statement: statement, from_ns: from_ns, bucket: Some(bucket) },
    interval_seconds: None,
    window: window
  })
end

fn prepare_entities(pool :: PoolHandle,
  org :: String,
  ir :: AggregateIr,
  ranking :: EntityRanking,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let events = ir.catalog_request.events
  let project = journal.project_id
  let entity = case ranking.identity do
    QueryEntityRef.Registry(id) ->
      let registered = Result.map_err(read_registered_query_entity(pool, org, project, events, id),
        catalog_error)?
      let bindings = for binding in registered do
        let slot = case binding.column do
          EntityColumn.ActorColumn -> EntitySlot.Actor
          EntityColumn.AccountColumn -> EntitySlot.Account
        end
        EntityEventBinding { event_id: binding.event_id, slot: slot }
      end
      EntitiesTarget.Registry(ResolvedEntity { entity_id: id, bindings: bindings })
    _ ->
      let binding = Result.map_err(read_shared_query_entity(pool,
          org,
          project,
          events,
          ranking.identity),
        catalog_error)?
      let slot = case binding.column do
        EntityColumn.ActorColumn -> EntitySlot.Actor
        EntityColumn.AccountColumn -> EntitySlot.Account
      end
      EntitiesTarget.Builtin(slot)
  end
  let time :: QueryTime = ir.timing
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let spec = EntitiesSpec {
    entity: entity,
    limit: ranking.limit,
    order: ranking.order,
    compare_previous: time.compare_previous,
    filters: invalid(resolve_event_filters(ir, fields))?,
    measures: invalid(resolve_entity_measures(ir, fields))?
  }
  let compiled = invalid(compile_entities_options(project, window, source, journal, fields, spec))?
  let earliest = if time.compare_previous do
    invalid(previous_query_start(window))?
  else
    window.from_ns
  end
  let relation = ScopedRelation {
    project_id: compiled.project_id,
    sql: compiled.sql,
    parameters: compiled.parameters
  }
  Ok(PreparedQuery {
    query: ScopedQuery { statement: relation, from_ns: earliest, bucket: Some(bucket) },
    interval_seconds: None,
    window: window
  })
end

fn timeline_event_refs(pool :: PoolHandle,
  org :: String,
  project :: Int,
  entity :: String) -> List<String>!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [org, "#{project}"])?
    let rows = Pg.query(conn,
      """
      SELECT DISTINCT event_type_id FROM public.registry_fields
      WHERE project_id = $1::bigint AND entity_id = $2 AND retired_at IS NULL
      ORDER BY event_type_id LIMIT 65
      """, ["#{project}", entity])?
    Ok(List.map(rows, fn row -> Map.get(row, "event_type_id") end))
  end)
end

fn prepare_timeline(pool :: PoolHandle,
  org :: String,
  ir :: AggregateIr,
  timeline :: TimelineSelection,
  journal :: EventDeletionJournal,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let project = journal.project_id
  let refs = ir.catalog_request
  let scoped = case timeline.identity do
    QueryEntityRef.Registry(entity) ->
      let events = if List.length(refs.events) == 0 do
        unavailable(timeline_event_refs(pool, org, project, entity))?
      else
        refs.events
      end
      if List.length(events) == 0 || List.length(events) > 64 do
        return Err(DashboardQueryError.InvalidQuery("Select one to 64 events with a registered binding for this entity."))
      end
      %{refs | events: events}
    _ -> refs
  end
  let catalog = Result.map_err(read_query_catalog(pool, org, project, scoped), catalog_error)?
  let entity = case timeline.identity do
    QueryEntityRef.Actor -> TimelinePageIdentity.Builtin(TimelineEntity.Actor(timeline.value))
    QueryEntityRef.Account -> TimelinePageIdentity.Builtin(TimelineEntity.Account(timeline.value))
    QueryEntityRef.Registry(id) ->
      let bindings = Result.map_err(read_registered_query_entity(pool,
          org,
          project,
          scoped.events,
          id),
        catalog_error)?
      let actors = for binding in bindings when binding.column == EntityColumn.ActorColumn do
        binding.event_id
      end
      TimelinePageIdentity.Registered(timeline.value, actors)
  end
  let time :: QueryTime = ir.timing
  let bucket = unavailable(query_bucket(now_ms, 30_000))?
  let window = invalid(align_window(time.window, bucket, ir.relative, now_ms))?
  let visibility = unavailable(read_event_visibility(pool, org, project))?
  let fields = invalid(relation_fields(catalog))?
  let source = if List.length(catalog.event_ids) == 0 do
    invalid(compile_project_events_relation(project, window, visibility, journal))?
  else
    invalid(compile_relation(project, window,
      RelationSource.EventRows(visibility, catalog.event_ids), journal, fields))?
  end
  let filters = invalid(resolve_event_filters(ir, fields))?
  let statement = invalid(compile_timeline_page(source, fields, filters,
    TimelinePage { identity: entity, order: timeline.order, limit: timeline.limit, cursor: timeline.cursor }))?
  Ok(PreparedQuery {
    query: ScopedQuery { statement: statement, from_ns: window.from_ns, bucket: Some(bucket) },
    interval_seconds: None,
    window: window
  })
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
  Ok(Json.encode(json {
    current: current,
    previous: previous,
    percentiles: List.map(selection.options.quantile_bps, fn level -> level / 100 end),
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
  let rows = case member(parse_json_value(result.body)?, "data") do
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

pub fn prepare_dashboard_query(
  pool :: PoolHandle,
  org_id :: String,
  journal :: EventDeletionJournal,
  ir :: AggregateIr,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  case ir.kind do
    AggregateKind.EntityTimeline(timeline) -> return prepare_timeline(pool, org_id, ir, timeline, journal, now_ms)
    _ -> ()
  end
  let project_id = journal.project_id
  let catalog = Result.map_err(read_query_catalog(pool, org_id, project_id, ir.catalog_request),
    catalog_error)?
  let fields = invalid(relation_fields(catalog))?
  let source = if List.length(catalog.event_ids) == 0 do
    RelationSource.LogRows
  else
    let visibility = unavailable(read_event_visibility(pool, org_id, project_id))?
    RelationSource.EventRows(visibility, catalog.event_ids)
  end
  case ir.kind do
    AggregateKind.Series -> prepare_series(ir, source, journal, fields, now_ms)
    AggregateKind.Scalar -> prepare_scalar(ir, source, journal, fields, now_ms)
    AggregateKind.Breakdown(options) -> prepare_breakdown(ir, options, source, journal, fields, now_ms)
    AggregateKind.Distribution(selection) -> prepare_distribution(ir, selection, source, journal, fields, now_ms)
    AggregateKind.Retention(selection) -> prepare_retention(pool, org_id, ir, selection, source, journal, fields, now_ms)
    AggregateKind.Funnel(selection) -> prepare_funnel(pool, org_id, ir, selection, source, journal, fields, now_ms)
    AggregateKind.Entities(ranking) -> prepare_entities(pool,
      org_id,
      ir,
      ranking,
      source,
      journal,
      fields,
      now_ms)
    AggregateKind.Rows(selection) ->
      let time :: QueryTime = ir.timing
      let scope = RowsSelectionScope {
        project_id: project_id, window: time.window, source: source, journal: journal,
        fields: fields, event_refs: List.zip(ir.catalog_request.events, catalog.event_ids)
      }
      prepare_rows(ir, selection, scope, now_ms)
    AggregateKind.EntityTimeline(_) -> Err(DashboardQueryError.QueryUnavailable)
  end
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
