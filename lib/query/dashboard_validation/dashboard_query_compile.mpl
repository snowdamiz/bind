from Catalog.QueryCatalog import (
  QueryEntityRef,
  read_scoped_query_catalog,
  read_scoped_registered_query_entity,
  read_scoped_shared_query_entity,
  relation_fields
)
from Catalog.StorageHistory import EntityColumn
from EventVisibility import EventDeletionJournal, read_scoped_event_visibility
from Ir.AggregateIr import (
  AggregateIr,
  AggregateKind,
  BreakdownOptions,
  DistributionSelection,
  EntityRanking,
  FunnelSelection,
  RetentionSelection,
  TimelineSelection,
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
from Kinds.EntityTimeline.Compiler import (
  TimelineEntity,
  TimelinePage,
  TimelinePageIdentity,
  compile_timeline_page
)
from Kinds.Funnel.Compiler import FunnelEntityColumn, FunnelSpec, FunnelStep, FunnelStepSpec, compile_funnel_periods
from Kinds.Retention.Retention import RetentionEntityRef, RetentionQuerySpec, RetentionReturn, compile_retention_periods
from Kinds.Rows.Rows import RowsSelection, RowsSelectionScope, compile_rows_selection
from Kinds.Scalar.Scalar import ScalarScope, compile_scalar_relation
from Kinds.Series.Series import SeriesInterval, compile_series
from QueryExecution import QueryBucket, ScopedQuery, query_bucket
from QueryRelation import (
  QueryWindow, RelationSource, ResolvedReadField, ScopedRelation, compile_project_events_relation, compile_relation
)
from QueryTime import QueryTime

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

pub struct PreparedQuery do
  query :: ScopedQuery
  interval_seconds :: Option<Int>
  window :: QueryWindow
end

pub fn align_window(window :: QueryWindow,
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

fn prepare_retention(conn :: borrow PgConn,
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
  let binding = Result.map_err(read_scoped_shared_query_entity(conn, journal.project_id, participating, selection.identity),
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

fn prepare_funnel(conn :: borrow PgConn,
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
  let binding = Result.map_err(read_scoped_shared_query_entity(conn, journal.project_id, participating, selection.identity),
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

fn prepare_entities(conn :: borrow PgConn,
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
      let registered = Result.map_err(read_scoped_registered_query_entity(conn, project, events, id),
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
      let binding = Result.map_err(read_scoped_shared_query_entity(conn,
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

fn timeline_event_refs(conn :: borrow PgConn,
  project :: Int,
  entity :: String) -> List<String>!String do
  let rows = Pg.query(conn,
    """
    SELECT DISTINCT event_type_id FROM public.registry_fields
    WHERE project_id = $1::bigint AND entity_id = $2 AND retired_at IS NULL
    ORDER BY event_type_id LIMIT 65
    """, ["#{project}", entity])?
  Ok(List.map(rows, fn row -> Map.get(row, "event_type_id") end))
end

fn prepare_timeline(conn :: borrow PgConn,
  ir :: AggregateIr,
  timeline :: TimelineSelection,
  journal :: EventDeletionJournal,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let project = journal.project_id
  let refs = ir.catalog_request
  let scoped = case timeline.identity do
    QueryEntityRef.Registry(entity) ->
      let events = if List.length(refs.events) == 0 do
        unavailable(timeline_event_refs(conn, project, entity))?
      else
        refs.events
      end
      if List.length(events) == 0 || List.length(events) > 64 do
        return Err(DashboardQueryError.InvalidQuery("Select one to 64 events with a registered binding for this entity."))
      end
      %{refs | events: events}
    _ -> refs
  end
  let catalog = Result.map_err(read_scoped_query_catalog(conn, project, scoped), catalog_error)?
  let entity = case timeline.identity do
    QueryEntityRef.Actor -> TimelinePageIdentity.Builtin(TimelineEntity.Actor(timeline.value))
    QueryEntityRef.Account -> TimelinePageIdentity.Builtin(TimelineEntity.Account(timeline.value))
    QueryEntityRef.Registry(id) ->
      let bindings = Result.map_err(read_scoped_registered_query_entity(conn,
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
  let visibility = unavailable(read_scoped_event_visibility(conn, project, true))?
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

## Compile against the caller's authorized registry and visibility snapshot.
pub fn prepare_scoped_dashboard_query(
  conn :: borrow PgConn,
  journal :: EventDeletionJournal,
  ir :: AggregateIr,
  now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  case ir.kind do
    AggregateKind.EntityTimeline(timeline) -> return prepare_timeline(conn, ir, timeline, journal, now_ms)
    _ -> ()
  end
  let project_id = journal.project_id
  let catalog = Result.map_err(read_scoped_query_catalog(conn, project_id, ir.catalog_request),
    catalog_error)?
  let fields = invalid(relation_fields(catalog))?
  let source = if List.length(catalog.event_ids) == 0 do
    RelationSource.LogRows
  else
    let visibility = unavailable(read_scoped_event_visibility(conn, project_id, true))?
    RelationSource.EventRows(visibility, catalog.event_ids)
  end
  case ir.kind do
    AggregateKind.Series -> prepare_series(ir, source, journal, fields, now_ms)
    AggregateKind.Scalar -> prepare_scalar(ir, source, journal, fields, now_ms)
    AggregateKind.Breakdown(options) -> prepare_breakdown(ir, options, source, journal, fields, now_ms)
    AggregateKind.Distribution(selection) -> prepare_distribution(ir, selection, source, journal, fields, now_ms)
    AggregateKind.Retention(selection) -> prepare_retention(conn, ir, selection, source, journal, fields, now_ms)
    AggregateKind.Funnel(selection) -> prepare_funnel(conn, ir, selection, source, journal, fields, now_ms)
    AggregateKind.Entities(ranking) -> prepare_entities(conn,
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

pub fn prepare_dashboard_query(pool :: PoolHandle, org_id :: String,
  journal :: EventDeletionJournal, ir :: AggregateIr, now_ms :: Int) -> Result<PreparedQuery, DashboardQueryError> do
  let prepared = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [org_id, "#{journal.project_id}"])?
    Ok(prepare_scoped_dashboard_query(conn, journal, ir, now_ms))
  end)
  unavailable(prepared)?
end
