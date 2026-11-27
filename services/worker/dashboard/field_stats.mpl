from Catalog.QueryCatalog import StatisticsEvent, read_statistics_catalog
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

struct FieldStatsDeletion do
  epoch :: Int
  journal :: EventDeletionJournal
end

## Supply trusted SQL from the deletion authority. The head query takes the
## project ID, returns epoch/deleted, and locks the head against writers through
## commit. Writers advance the epoch with every decision change. The records
## query takes project ID and epoch and returns up to 1025 rec_seq rows so an
## oversized journal can be rejected.
pub struct FieldStatsDeletionAuthority do
  lock_head_sql :: String
  read_records_sql :: String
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

fn authority(worker :: FieldStatsWorker) -> FieldStatsDeletionAuthority!String do
  Option.ok_or(worker.deletions, "field statistics deletion authority is unavailable")
end

fn deletion_decision(conn :: borrow PgConn,
  project :: FieldStatsProject,
  source :: FieldStatsDeletionAuthority) -> FieldStatsDeletion!String do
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
  Ok(FieldStatsDeletion { epoch: head.epoch,
    journal: EventDeletionJournal { project_id: project.project_id, deletions: ExcludeRecords(excluded) } })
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
  let before_read = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scope(conn, project)?
    let deletion = deletion_decision(conn, project, resolve)?
    if source_revision(conn, project)? != snapshot.revision do
      return Ok(None)
    end
    Ok(Some(deletion))
  end)?
  let deletion = case before_read do
    Some(decision) -> decision
    None -> return Ok(FieldStatsOutcome.Superseded)
  end
  let result = read_field_statistics(worker.clickhouse, project.project_id,
    target.cutoff_ns, snapshot.visibility, deletion.journal, event.storage_id, event.fields)?
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scope(conn, project)?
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
      """, ["#{project.project_id}", event.id, "#{target.cutoff_ns}", "#{snapshot.revision}",
        "#{deletion.epoch}", "[" <> String.join(fields, ",") <> "]", Json.encode(result)])?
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

## Both daily and first inline callers use this entry with a trusted cutoff.
## A retry at the same cutoff can finish any events left by a failed attempt.
pub fn refresh_field_stats(pool :: PoolHandle,
  worker :: FieldStatsWorker,
  target :: FieldStatsRefresh) -> List<FieldStatsEventOutcome>!String do
  let resolve = authority(worker)?
  if target.project.project_id < 1 || target.project.project_id > 4294967295 || target.cutoff_ns <= 0 do
    return Err("field statistics require a UInt32 project and a positive cutoff")
  end
  let snapshot = capture(pool, target.project)?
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
    scope(conn, project)?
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
