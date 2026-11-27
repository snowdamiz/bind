from FieldStats import (
  FieldStatsDeletionAuthority,
  FieldStatsDeletionQueries,
  FieldStatsEventOutcome,
  FieldStatsOutcome,
  FieldStatsProject,
  FieldStatsRefresh,
  FieldStatsWorker,
  cached_field_stats,
  field_stats_worker,
  refresh_field_stats,
  refresh_scoped_field_stats
)
from Logs import ClickHouseLogReader

fn reader() -> ClickHouseLogReader do
  ClickHouseLogReader { endpoint: Env.get("STATS_CH", ""), user: "fixture_stats", password: "" }
end

fn stats_worker() -> FieldStatsWorker do
  let source = FieldStatsDeletionQueries {
    lock_head_sql: "SELECT epoch, deleted FROM public.fixture_deletion_authority WHERE project_id = $1::bigint FOR SHARE",
    read_records_sql: """
      SELECT rec_seq::text FROM public.fixture_deletion_records
      WHERE (project_id, epoch) = ($1::bigint, $2::bigint) LIMIT 1025
      """
  }
  case Env.get("STATS_AUTHORITY", "") do
    "real" -> field_stats_worker(reader())
    "missing" -> FieldStatsWorker { clickhouse: reader(), deletions: None }
    _ -> FieldStatsWorker {
      clickhouse: reader(),
      deletions: Some(FieldStatsDeletionAuthority.SyntheticJournal(source))
    }
  end
end

fn show_outcomes(outcomes :: List<FieldStatsEventOutcome>) -> Unit do
  for result in outcomes do
    let status = case result.outcome do
      FieldStatsOutcome.Published -> "published"
      FieldStatsOutcome.Current -> "current"
      FieldStatsOutcome.Superseded -> "superseded"
    end
    println("#{result.event_id}:#{status}")
  end
  ()
end

fn jobs(pool :: PoolHandle, project :: FieldStatsProject, command :: String) -> Unit!String do
  case command do
    "migrate" ->
      let _ = Jobs.migrate(pool)?
      Ok(())
    _ ->
      let _ = Jobs.enqueue(pool,
        "bind-dashboard-field-stats",
        json {
          worker: "dashboard.field_stats",
          version: 1,
          queue: "dashboard_field_stats",
          args: json { project_id: project.project_id, org_id: project.org_id },
          request_key: Env.get("STATS_REQUEST_KEY", ""),
          max_attempts: 1
        })?
      Ok(())
  end
end

fn stats(pool :: PoolHandle, project :: FieldStatsProject, command :: String) -> Unit!String do
  case command do
    "read" ->
      case cached_field_stats(pool, stats_worker(), project, Env.get("STATS_EVENT", "evt_Paid"))? do
        Some(stats) -> println(Json.encode(stats))
        None -> println("null")
      end
    _ ->
      let cutoff = Option.ok_or(String.to_int(Env.get("STATS_CUTOFF", "")), "invalid cutoff")?
      let target = FieldStatsRefresh { project: project, cutoff_ns: cutoff }
      if command == "first" do
        show_outcomes(refresh_scoped_field_stats(pool, reader(), target)?)
      else
        show_outcomes(refresh_field_stats(pool, stats_worker(), target)?)
      end
  end
  Ok(())
end

fn run() -> Unit!String do
  let command = Env.get("STATS_COMMAND", "refresh")
  let project = FieldStatsProject {
    org_id: Env.get("STATS_ORG", "00000000-0000-0000-0000-000000000001"),
    project_id: Option.ok_or(String.to_int(Env.get("STATS_PROJECT", "1")), "invalid project")?
  }
  let result = case command do
    "migrate" | "enqueue" ->
      let pool = Pool.open(Env.get("STATS_QUEUE_PG", ""), 1, 4, 5000)?
      let result = jobs(pool, project, command)
      Pool.close(pool)
      result
    _ ->
      let pool = Pool.open(Env.get("STATS_PG", ""), 1, 1, 5000)?
      let result = stats(pool, project, command)
      Pool.close(pool)
      result
  end
  result
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
