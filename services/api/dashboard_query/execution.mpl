from Catalog.QueryCatalog import read_query_catalog, relation_fields
from EventVisibility import EventDeletionJournal, EventDeletions, read_event_visibility
from Ir.Series.SeriesIr import SeriesIr, measure_names, resolve_series_ir
from Kinds.Series.Series import SeriesInterval, compile_series
from QueryExecution import QueryExecutor, QueryScope, ScopedQuery, execute, query_bucket
from QueryRelation import QueryWindow, RelationSource, ScopedRelation
from QueryTime import QueryTime

pub struct DeletionDecision do
  journal :: EventDeletionJournal
  epoch :: Int
end

# Return the current committed project epoch and resolved record exclusions
# together. Missing or incomplete journal state must return Err.
pub type ReadDeletions = Fun(PoolHandle, String, Int) -> Result<DeletionDecision, String>

pub struct DashboardQueryBackend do
  executor :: QueryExecutor
  read_deletions :: ReadDeletions
end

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
    || String.starts_with(error, "registry field ") do
    DashboardQueryError.InvalidQuery("Use an active field or event ID from the selected project and event source.")
  else
    DashboardQueryError.QueryUnavailable
  end
end

fn registry_version(pool :: PoolHandle, org_id :: String, project_id :: Int) -> Int!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let project = "#{project_id}"
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [org_id, project])?
      let rows = Pg.query(conn,
        """
      SELECT coalesce(
        (SELECT max(snapshot_version) FROM public.registry_project_snapshots WHERE project_id = $1::bigint),
        (SELECT min(version) FROM public.registry_snapshots)
      )::text AS version
      WHERE public.event_visibility_project() = $1::bigint
        AND row_security_active('public.registry_project_snapshots'::regclass)
      """,
        [project])?
      case rows do
        [row] ->
          case String.to_int(Map.get(row, "version")) do
            Some(version) when version > 0 -> Ok(version)
            _ -> Err("registry has no version")
          end
        _ -> Err("registry scope unavailable")
      end
    end)
end

fn deletion_decision(backend :: DashboardQueryBackend,
  pool :: PoolHandle,
  org_id :: String,
  project_id :: Int) -> Result<DeletionDecision, DashboardQueryError> do
  let decision = unavailable(backend.read_deletions(pool, org_id, project_id))?
  if decision.journal.project_id != project_id || decision.epoch < 0 do
    return Err(DashboardQueryError.QueryUnavailable)
  end
  case decision.journal.deletions do
    EventDeletions.ExcludeRecords(records) when List.length(records) > 1024 ->
      Err(DashboardQueryError.QueryUnavailable)
    _ -> Ok(decision)
  end
end

pub fn run_series(backend :: DashboardQueryBackend,
  pool :: PoolHandle,
  org_id :: String,
  project_id :: Int,
  ir :: SeriesIr,
  now_ms :: Int) -> Result<String, DashboardQueryError> do
  let version = unavailable(registry_version(pool, org_id, project_id))?
  let catalog = Result.map_err(read_query_catalog(pool, org_id, project_id, ir.catalog_request),
    catalog_error)?
  let fields = invalid(relation_fields(catalog))?
  let source = if List.length(catalog.event_ids) == 0 do
    RelationSource.LogRows
  else
    let visibility = unavailable(read_event_visibility(pool, org_id, project_id))?
    RelationSource.EventRows(visibility, catalog.event_ids)
  end
  let deletion = deletion_decision(backend, pool, org_id, project_id)?
  let time :: QueryTime = ir.timing
  let query = invalid(resolve_series_ir(ir, fields, time))?
  let initial = invalid(compile_series(project_id, source, deletion.journal, fields, query))?
  let bucket = unavailable(query_bucket(now_ms, initial.interval_seconds * 1000))?
  let (series, window) = if ir.relative do
    let shift_ns = (now_ms - bucket.start_ms) * 1_000_000
    let window :: QueryWindow = time.window
    let anchored = %{window |
      from_ns: window.from_ns - shift_ns,
      until_ns: window.until_ns - shift_ns
    }
    let stable = %{query |
      window: anchored,
      interval: SeriesInterval.Seconds(initial.interval_seconds)
    }
    let compiled = invalid(compile_series(project_id, source, deletion.journal, fields, stable))?
    (compiled, anchored)
  else
    (initial, time.window)
  end
  let oldest = if time.compare_previous do
    window.from_ns - (window.until_ns - window.from_ns)
  else
    window.from_ns
  end
  let statement = ScopedRelation {
    project_id: series.project_id,
    sql: series.sql,
    parameters: series.parameters
  }
  let scope = QueryScope {
    project_id: project_id,
    registry_snapshot: version,
    deletion_epoch: deletion.epoch
  }
  let result = unavailable(execute(backend.executor,
    scope,
    ScopedQuery { statement: statement, from_ns: oldest, bucket: Some(bucket) }))?
  let data = unavailable(Json.parse(result.body))?
  let rows = unavailable(Json.object_get(data, "data"))?
  let size = if result.rows < 5 do
    result.rows
  else
    5
  end
  let sample = for index in 0..size do
    unavailable(Json.array_get(rows, index))?
  end
  let encoded_sample = "[" <> String.join(List.map(sample, Json.encode), ",") <> "]"
  let sample_json = unavailable(Json.parse(encoded_sample))?
  let latest_version = unavailable(registry_version(pool, org_id, project_id))?
  let latest_deletion = deletion_decision(backend, pool, org_id, project_id)?
  if latest_version != version || latest_deletion.epoch != deletion.epoch do
    return Err(DashboardQueryError.QueryUnavailable)
  end
  let measure_keys = measure_names(ir)
  let group_keys = ir.group_names
  let interval = series.interval_seconds
  Ok(Json.encode(json {
    interval_seconds: interval,
    measures: measure_keys,
    group_by: group_keys,
    rows: rows,
    row_count: result.rows,
    sample: sample_json,
    cache_hit: result.cache_hit,
    queried_at_ms: result.queried_at_ms,
    age_ms: result.age_ms,
    expires_at_ms: result.expires_at_ms
  }))
end
