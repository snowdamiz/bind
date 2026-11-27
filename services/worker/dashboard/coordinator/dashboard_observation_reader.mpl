from ArchetypeInput import ArchetypeInput, EntityLink
from Catalog.StorageHistory import StorageEra
from CoordinatorInputs import DashboardCoordinatorError, DashboardLoadBasis, DashboardObservations, retry, scoped
from DashboardObservationCatalog import ObservationEvent, read_observation_catalog
from DashboardRuns import DashboardRunRef
from DeletionJournal import decode_deletion_snapshot
from EventVisibility import EventDeletionJournal, compile_event_predicate, read_scoped_event_visibility
from Logs import ClickHouseLogReader, scoped_log_request
from PatchTypes import ScopeChoices
from QueryExecution import QueryScope
from QueryRelation import QueryParameter, QueryWindow, ScopedRelation, compile_relation
from Redact import guard_policy, scan_scalar

struct ObservationSource do
  registry_epoch :: Int
  epoch :: Int
  decision :: String
  rec_seqs :: String
  source_revision :: Int
  head_revision :: Option<Int>
end deriving(Row)

struct ObservationCapture do
  source_revision :: Int
  journal :: EventDeletionJournal
  event_predicate :: String
  catalog :: List<ObservationEvent>
end

fn begin_read(conn :: borrow PgConn, basis :: DashboardLoadBasis) -> Unit!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
  scoped(conn, basis.run)
end

fn exclusion_ids(value :: Json) -> Set<String>!String do
  let count = Json.array_length(value)?
  if count > 1024 do return Err("dashboard exclusions exceed 1024 record identities") end
  let ids = for i in 0..count do
    let id = U64.parse(Json.as_string(Json.array_get(value, i)?)?)?
    U64.to_string(id)
  end
  Ok(Set.from_list(ids))
end

fn authority(conn :: borrow PgConn, basis :: DashboardLoadBasis) -> Result<ObservationSource, DashboardCoordinatorError>!String do
  let project = "#{basis.run.project_id}"
  let rows = Pg.query(conn, """
    SELECT b.registry_epoch, d.epoch, d.decision, d.rec_seqs::text,
      public.field_stats_revision($1::bigint) AS source_revision, head.head_revision
    FROM public.dashboard_save_basis($1::bigint) b
    JOIN public.deletion_read_snapshot($1::bigint) d ON (d.epoch, d.decision) = (b.deletion_epoch, b.decision)
    LEFT JOIN public.dashboards head ON head.project_id = $1::bigint
    WHERE row_security_active('public.registry_project_snapshots'::regclass)
    """, [project])?
  let row = case rows do
    [row] -> ObservationSource.from_row(row)?
    _ -> return Ok(Err(Stopped("observation_authority_unavailable")))
  end
  if row.epoch != basis.authority.deletion_epoch || row.decision != "exclude_records" do
    return Ok(Err(Stopped("deletion_changed")))
  end
  if row.registry_epoch != basis.authority.registry_snapshot do
    return Ok(Err(Stopped("registry_changed")))
  end
  if row.head_revision != basis.base_revision do
    return Ok(Err(Stopped("stale_revision")))
  end
  let current = exclusion_ids(Json.parse(row.rec_seqs)?)?
  let claimed = exclusion_ids(basis.excluded_records)?
  if Set.size(current) != Set.size(claimed) || !List.all(Set.to_list(current), fn id -> Set.contains(claimed, id) end) do
    return Ok(Err(Stopped("deletion_changed")))
  end
  Ok(Ok(row))
end

fn capture(pool :: PoolHandle, basis :: DashboardLoadBasis) -> ObservationCapture!DashboardCoordinatorError do
  retry(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    begin_read(conn, basis)?
    case authority(conn, basis)? do
      Err(reason) -> Ok(Err(reason))
      Ok(source) ->
        let project = basis.run.project_id
        let deletion = decode_deletion_snapshot([Map.from_list([
          ("epoch", "#{source.epoch}"), ("decision", source.decision), ("rec_seqs", source.rec_seqs)
        ])], project)?
        let visibility = read_scoped_event_visibility(conn, project, false)?
        let predicate = compile_event_predicate(visibility, deletion.journal)?
        let catalog = read_observation_catalog(conn, project, basis.cutoff_ns)?
        Ok(Ok(ObservationCapture { source_revision: source.source_revision, journal: deletion.journal,
          event_predicate: predicate.sql, catalog: catalog }))
    end
  end))?
end

fn verify(pool :: PoolHandle, basis :: DashboardLoadBasis, source_revision :: Int) -> Unit!DashboardCoordinatorError do
  let read = retry(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    begin_read(conn, basis)?
    authority(conn, basis)
  end))?
  let current = read?
  if current.source_revision != source_revision do
    return Err(Retry("event visibility changed during dashboard observation"))
  end
  Ok(())
end

fn window_bindings(from_time :: Int, until :: Int) -> List<QueryParameter> do
  [QueryParameter { name: "param_read_from", value: "#{from_time}" },
    QueryParameter { name: "param_read_until", value: "#{until}" }]
end

fn ceil_ms(ns :: Int) -> Int do
  if ns % 1000000 > 0 do ns / 1000000 + 1 else ns / 1000000 end
end

fn role_count(catalog :: List<ObservationEvent>, column :: String,
  select_eras :: Fun(ObservationEvent) -> List<StorageEra>) -> String do
  let ids = List.flat_map(catalog, fn entry ->
    List.map(select_eras(entry), fn era ->
      "(#{U64.to_string(entry.storage_id)},#{U64.to_string(era.template)},#{era.version})"
    end)
  end)
  if List.length(ids) == 0 do return "'' AS #{column}_count" end
  let tuples = String.join(ids, ",")
  "toString(countIf(notEmpty(#{column}) AND (event_id, template_id, parser_version) IN (#{tuples}))) AS #{column}_count"
end

fn event_query(capture :: ObservationCapture) -> String do
  let ids = String.join(List.map(capture.catalog, fn entry -> U64.to_string(entry.storage_id) end), ",")
  let actor_sql = role_count(capture.catalog, "actor", fn entry -> entry.actor_eras end)
  let account = role_count(capture.catalog, "account", fn entry -> entry.account_eras end)
  """
  SELECT toString(event_id) AS id, toString(count()) AS volume,
    toString(toUnixTimestamp64Milli(max(ts))) AS last_seen,
    toString(if(min(severity) = max(severity) AND min(severity) > 0, min(severity), NULL)) AS severity,
    #{actor_sql}, #{account}
  FROM bind.events
  WHERE #{capture.event_predicate} AND event_id IN (#{ids})
    AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
    AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
  GROUP BY event_id
  """
end

fn scopes_sql(column :: String) -> String do
  let value = "toString(#{column})"
  "arraySort(groupUniqArrayIf(33)(#{value}, match(#{value}, '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$'))) AS #{column}"
end

fn log_query(relation :: ScopedRelation) -> String do
  """
  SELECT toString(count()) AS volume, toString(countIf(severity >= 17)) AS errors,
    toString(toUnixTimestamp64Nano(maxOrNull(ts))) AS last_seen,
    #{scopes_sql("env")}, #{scopes_sql("service")}, #{scopes_sql("release")}
  FROM (#{relation.sql})
  """
end

fn query(reader :: ClickHouseLogReader, project :: Int, sql :: String,
  bindings :: List<QueryParameter>, limit :: Int) -> List<Json>!String do
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do return Err("dashboard observation SQL exceeds its byte budget") end
  let request = scoped_log_request(reader, project, 7000, 524288)
    |> Http.query("default_format", "JSON")
    |> Http.body(sql)
  let bound = List.reduce(bindings, request, fn handle, pair -> Http.query(handle, pair.name, pair.value) end)
  let response = Result.map_err(Http.send(bound), fn _ -> "ClickHouse dashboard observation transport failed" end)?
  if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
    return Err("ClickHouse dashboard observation failed: HTTP #{response.status}")
  end
  let payload = Json.parse(response.body)?
  let statistics = Json.object_get(payload, "statistics")?
  let read = Json.as_int(Json.object_get(statistics, "rows_read")?)?
  let rows = Json.object_get(payload, "data")?
  let count = Json.array_length(rows)?
  if read < 0 || read > 500_000_000 || count > limit do
    return Err("dashboard observation result exceeds its budget")
  end
  Ok(for index in 0..count do Json.array_get(rows, index)? end)
end

fn metric(row :: Json, key :: String) -> Int!String do
  let value = Json.as_string(Json.object_get(row, key)?)?
  Option.ok_or(String.to_int(value), "invalid dashboard observation metric: #{key}")
end

fn optional_metric(row :: Json, key :: String) -> Option<Int>!String do
  let value = Json.object_get(row, key)?
  if Json.encode(value) == "null" do return Ok(None) end
  Ok(Some(metric(row, key)?))
end

fn choices(row :: Json, key :: String) -> List<String>!String do
  let array = Json.object_get(row, key)?
  let count = Json.array_length(array)?
  if count > 32 do return Ok([]) end
  let values = for index in 0..count do Json.as_string(Json.array_get(array, index)?)? end
  Ok(List.filter(values, fn value -> List.length(scan_scalar(value, "", false, guard_policy())) == 0 end))
end

fn with_coverage(role :: Option<EntityLink>, row :: Json, key :: String) -> Option<EntityLink>!String do
  case role do
    None -> Ok(None)
    Some(binding) ->
      let present = metric(row, key)?
      Ok(Some(%{binding | present_rows_7d: Some(present)}))
  end
end

fn observations(catalog :: List<ObservationEvent>, rows :: List<Json>, logs :: Json) -> DashboardObservations!String do
  let pairs = for row in rows do
    let id = Json.as_string(Json.object_get(row, "id")?)?
    let entry = (id, row)
    entry
  end
  let by_id = Map.from_list(pairs)
  let measured = for entry in catalog do
    let event = entry.event
    let id = U64.to_string(entry.storage_id)
    if Map.has_key(by_id, id) do
      let row = Map.get(by_id, id)
      let count = metric(row, "volume")?
      let severity = optional_metric(row, "severity")?
      let seen = metric(row, "last_seen")? / 1000
      let actor_binding = with_coverage(event.actor_link, row, "actor_count")?
      let account = with_coverage(event.account_link, row, "account_count")?
      (%{event | events_7d: Some(count), severity: severity, actor_link: actor_binding, account_link: account}, Some(seen))
    else
      (%{event | events_7d: Some(0)}, None)
    end
  end
  let seen = List.flat_map(measured, fn((event, at)) ->
    case at do
      Some(seconds) -> [(event.id, seconds)]
      None -> []
    end
  end)
  let since = optional_metric(logs, "last_seen")?
  let scope = ScopeChoices { env: choices(logs, "env")?, services: choices(logs, "service")?, release: choices(logs, "release")? }
  Ok(DashboardObservations {
    archetypes: ArchetypeInput { events: List.map(measured, fn((event, _)) -> event end),
      actor_history: None, error_records: Some(metric(logs, "errors")?), release_volume: [] },
    last_seen_by_event: Map.from_list(seen),
    project_events_7d: Some(metric(logs, "volume")?),
    project_last_seen: Option.map(since, fn ns -> ns / 1000000000 end),
    usage_by_archetype: Map.new(), retirements: Map.new(), scope: scope
  })
end

## Bind the caller's authorized worker pool and a per-run resolver for the
## scoped dashboard ClickHouse reader. The coordinator still hydrates field stats.
pub fn dashboard_observation_reader(pool :: PoolHandle,
  reader_for :: Fun(DashboardRunRef) -> ClickHouseLogReader!DashboardCoordinatorError) -> Fun(DashboardLoadBasis) -> DashboardObservations!DashboardCoordinatorError do
  fn(basis) do
    let project = basis.run.project_id
    if project < 1 || project > 4_294_967_295 || project != basis.authority.project_id || basis.cutoff_ns <= 0 do
      return Err(Permanent("invalid dashboard observation basis"))
    end
    let captured = capture(pool, basis)?
    let reader = reader_for(basis.run)?
    if reader.endpoint == "" || String.contains(reader.endpoint, "?") || String.contains(reader.endpoint, "#")
      || reader.user == "" do
      return Err(Permanent("dashboard observations require a configured ClickHouse reader"))
    end
    let window = QueryWindow { from_ns: basis.cutoff_ns - 604_800_000_000_000, until_ns: basis.cutoff_ns }
    let logs = retry(compile_relation(project, window, LogRows, captured.journal, []))?
    let read_logs = query(reader, project, log_query(logs), logs.parameters, 1)
    let read_events = case captured.catalog do
      [] -> Ok([])
      _ ->
        let bindings = window_bindings(ceil_ms(window.from_ns), ceil_ms(window.until_ns))
        query(reader, project, event_query(captured), bindings, List.length(captured.catalog))
    end
    verify(pool, basis, captured.source_revision)?
    let project_row = case retry(read_logs)? do
      [row] -> row
      _ -> return Err(Retry("dashboard project observation requires one aggregate row"))
    end
    retry(observations(captured.catalog, retry(read_events)?, project_row))
  end
end
