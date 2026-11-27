from Catalog.QueryCatalog import StatisticsEvent, read_statistics_catalog
from DeletionJournal import DeletionDecision, decode_deletion_snapshot
from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventVisibilitySnapshot,
  read_scoped_event_visibility
)
from FieldStatistics import StatisticsField, read_field_statistics
from Logs import ClickHouseLogReader
from QueryRelation import ResolvedReadField

pub struct FieldStatsProject do
  org_id :: String
  project_id :: Int
end

pub struct FieldStatsRefresh do
  project :: FieldStatsProject
  cutoff_ns :: Int
end

## Fixture seam for exercising races independently of the production journal.
pub struct FieldStatsDeletionQueries do
  lock_head_sql :: String
  read_records_sql :: String
end

pub type FieldStatsDeletionAuthority do
  ProjectJournal
  SyntheticJournal(FieldStatsDeletionQueries)
end

struct DeletionHead do
  epoch :: Int
  deleted :: Bool
end deriving(Row)

pub struct FieldStatsWorker do
  clickhouse :: ClickHouseLogReader
  deletions :: Option<FieldStatsDeletionAuthority>
end

pub type FieldStatsOutcome do
  Published
  Current
  Superseded
end

pub struct FieldStatsEventOutcome do
  event_id :: String
  outcome :: FieldStatsOutcome
end

struct FieldStatsSnapshot do
  revision :: Int
  events :: List<StatisticsEvent>
  visibility :: EventVisibilitySnapshot
end

pub fn field_stats_worker(clickhouse :: ClickHouseLogReader) -> FieldStatsWorker do
  FieldStatsWorker { clickhouse: clickhouse, deletions: Some(ProjectJournal) }
end

fn scope(conn :: borrow PgConn, project :: FieldStatsProject) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [project.org_id, "#{project.project_id}"])?
  let allowed = Pg.query(conn, """
    SELECT 1 WHERE public.event_visibility_project() = $1::bigint
      AND row_security_active('public.registry_project_snapshots'::regclass)
    """, ["#{project.project_id}"])?
  if List.length(allowed) != 1 do
    return Err("field statistics require matching project and organization scopes under RLS")
  end
  Ok(())
end

fn scope_for_deletion_lock(conn :: borrow PgConn, project :: FieldStatsProject) -> Unit!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
  scope(conn, project)
end

fn authority(worker :: FieldStatsWorker) -> FieldStatsDeletionAuthority!String do
  Option.ok_or(worker.deletions, "field statistics deletion authority is unavailable")
end

fn synthetic_deletion_decision(conn :: borrow PgConn,
  project :: FieldStatsProject,
  source :: FieldStatsDeletionQueries) -> DeletionDecision!String do
  let id = "#{project.project_id}"
  let rows = Pg.query(conn, source.lock_head_sql, [id])?
  let head = case rows do
    [row] -> DeletionHead.from_row(row)?
    _ -> return Err("field statistics deletion authority has no unique project head")
  end
  if head.epoch < 0 do
    return Err("field statistics require a current deletion epoch")
  end
  if head.deleted do
    return Err("field statistics project is deleted")
  end
  let records = Pg.query(conn, source.read_records_sql, [id, "#{head.epoch}"])?
  if List.length(records) > 1024 do
    return Err("field statistics deletion decision exceeds 1024 record identities")
  end
  let excluded = for row in records do
    U64.parse(Map.get(row, "rec_seq"))?
  end
  Ok(DeletionDecision { epoch: head.epoch,
    journal: EventDeletionJournal { project_id: project.project_id, deletions: ExcludeRecords(excluded) } })
end

fn deletion_decision(conn :: borrow PgConn,
  project :: FieldStatsProject,
  source :: FieldStatsDeletionAuthority) -> DeletionDecision!String do
  let decision = case source do
    SyntheticJournal(queries) -> synthetic_deletion_decision(conn, project, queries)?
    ProjectJournal ->
      let rows = Pg.query(conn, """
        SELECT epoch::text, decision, rec_seqs::text FROM public.field_stats_lock_deletion_snapshot($1::bigint)
        """, ["#{project.project_id}"])?
      decode_deletion_snapshot(rows, project.project_id)?
  end
  case decision.journal.deletions do
    ExcludeRecords(_) -> Ok(decision)
    ProjectDeleted -> Err("field statistics project is deleted")
  end
end

fn source_revision(conn :: borrow PgConn, project :: FieldStatsProject) -> Int!String do
  let rows = Pg.query(conn, "SELECT public.field_stats_revision($1::bigint)::text AS revision",
    ["#{project.project_id}"])?
  case rows do
    [row] -> Option.ok_or(String.to_int(Map.get(row, "revision")), "field statistics revision unavailable")
    _ -> Err("field statistics revision unavailable")
  end
end

fn capture(pool :: PoolHandle, project :: FieldStatsProject) -> FieldStatsSnapshot!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
    scope(conn, project)?
    let revision = source_revision(conn, project)?
    let events = read_statistics_catalog(conn, project.project_id)?
    let visibility = read_scoped_event_visibility(conn, project.project_id, false)?
    Ok(FieldStatsSnapshot { revision: revision, events: events, visibility: visibility })
  end)
end

fn refresh_event(pool :: PoolHandle,
  worker :: FieldStatsWorker,
  target :: FieldStatsRefresh,
  snapshot :: FieldStatsSnapshot,
  resolve :: FieldStatsDeletionAuthority,
  event :: StatisticsEvent) -> FieldStatsOutcome!String do
  let project = target.project
  let basis = ["#{project.project_id}", event.id, "#{target.cutoff_ns}", "#{snapshot.revision}"]
  let before_read = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scope_for_deletion_lock(conn, project)?
    let deletion = deletion_decision(conn, project, resolve)?
    let rows = Pg.query(conn, """
      SELECT public.field_stats_refresh_status($1::bigint, $2, $3::bigint, $4::bigint, $5::bigint) AS status
      """, List.append(basis, "#{deletion.epoch}"))?
    case rows do
      [row] -> Ok((Map.get(row, "status"), deletion))
      _ -> Err("field statistics refresh check returned an invalid result")
    end
  end)?
  let (status, deletion) = before_read
  case status do
    "current" -> return Ok(FieldStatsOutcome.Current)
    "superseded" -> return Ok(FieldStatsOutcome.Superseded)
    "refresh" -> ()
    _ -> return Err("field statistics refresh check returned an invalid status")
  end
  let result = read_field_statistics(worker.clickhouse, project.project_id,
    target.cutoff_ns, snapshot.visibility, deletion.journal, event.storage_id, event.fields)?
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scope_for_deletion_lock(conn, project)?
    let current = deletion_decision(conn, project, resolve)?
    if current.epoch != deletion.epoch do
      return Ok(FieldStatsOutcome.Superseded)
    end
    let fields = List.map(event.fields, fn(entry :: StatisticsField) do
      let field :: ResolvedReadField = entry.field
      Json.encode_string(field.field_id)
    end)
    let rows = Pg.query(conn, """
      SELECT public.publish_field_stats($1::bigint, $2, $3::bigint, $4::bigint, $5::bigint,
        $6::jsonb, $7::jsonb) AS outcome
      """, basis ++ ["#{deletion.epoch}", "[" <> String.join(fields, ",") <> "]", Json.encode(result)])?
    case rows do
      [row] ->
        case Map.get(row, "outcome") do
          "published" -> Ok(FieldStatsOutcome.Published)
          "current" -> Ok(FieldStatsOutcome.Current)
          "superseded" -> Ok(FieldStatsOutcome.Superseded)
          _ -> Err("field statistics publication returned an invalid outcome")
        end
      _ -> Err("field statistics publication returned an invalid result")
    end
  end)
end

pub fn refresh_field_stats(pool :: PoolHandle,
  worker :: FieldStatsWorker,
  target :: FieldStatsRefresh) -> List<FieldStatsEventOutcome>!String do
  let resolve = authority(worker)?
  if target.project.project_id < 1 || target.project.project_id > 4294967295 || target.cutoff_ns <= 0 do
    return Err("field statistics require a UInt32 project and a positive cutoff")
  end
  let snapshot = capture(pool, target.project)?
  if List.length(snapshot.events) == 0 do
    Repo.transaction(pool, fn(conn :: borrow PgConn) do
      scope_for_deletion_lock(conn, target.project)?
      let _ = deletion_decision(conn, target.project, resolve)?
      Ok(())
    end)?
  end
  let results = for event in snapshot.events do
    let outcome = refresh_event(pool, worker, target, snapshot, resolve, event)?
    FieldStatsEventOutcome { event_id: event.id, outcome: outcome }
  end
  Ok(results)
end

pub fn cached_field_stats(pool :: PoolHandle, worker :: FieldStatsWorker,
  project :: FieldStatsProject, event_id :: String) -> Option<Json>!String do
  let resolve = authority(worker)?
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scope_for_deletion_lock(conn, project)?
    let decision = deletion_decision(conn, project, resolve)?
    let rows = Pg.query(conn, """
      SELECT result::text AS payload FROM public.read_field_stats($1::bigint, $2, $3::bigint) AS result
      WHERE result IS NOT NULL
      """, ["#{project.project_id}", event_id, "#{decision.epoch}"])?
    if List.length(rows) == 0 do
      return Ok(None)
    end
    case rows do
      [row] -> Ok(Some(Json.parse(Map.get(row, "payload"))?))
      _ -> Err("field statistics read returned an invalid result")
    end
  end)
end

## The dashboard agent can run this inline with its persisted run cutoff.
## Daily Jobs uses the same path with its durable UTC cutoff.
pub fn refresh_scoped_field_stats(pool :: PoolHandle,
  clickhouse :: ClickHouseLogReader,
  target :: FieldStatsRefresh) -> List<FieldStatsEventOutcome>!String do
  let worker = field_stats_worker(clickhouse)
  let outcomes = refresh_field_stats(pool, worker, target)?
  for result in outcomes do
    case result.outcome do
      FieldStatsOutcome.Superseded ->
        case cached_field_stats(pool, worker, target.project, result.event_id)? do
          None -> return Err("field statistics authority changed during refresh")
          Some(stats) ->
            let cutoff = Json.as_string(Json.object_get(stats, "cutoff_ns")?)?
            let current = Option.ok_or(String.to_int(cutoff), "invalid cached field statistics cutoff")?
            if current < target.cutoff_ns do
              return Err("field statistics authority changed during refresh")
            end
        end
      _ -> ()
    end
  end
  Ok(outcomes)
end
