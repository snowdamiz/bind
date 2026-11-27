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
from FieldStatsJobs import field_stats_queue, field_stats_worker_name, handle_daily_field_stats, schedule_daily_field_stats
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
    _ -> FieldStatsWorker { clickhouse: reader(), deletions: Some(FieldStatsDeletionAuthority.SyntheticJournal(source)) }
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

fn handle(context :: String) -> String do
  handle_daily_field_stats(context, "field_stats_fixture", Env.get("STATS_QUEUE_PG", ""),
    Env.get("STATS_PG", ""), fn _ -> Ok(reader()) end)
end

fn jobs(pool :: PoolHandle, project :: FieldStatsProject, command :: String) -> Unit!String do
  case command do
    "migrate" ->
      let _ = Jobs.migrate(pool)?
      Ok(())
    "schedule" ->
      println(schedule_daily_field_stats(pool, "field_stats_fixture", project)?)
      Ok(())
    _ ->
      Process.install_shutdown_signals()
      let workers = Json.parse("""[{"worker":"#{field_stats_worker_name()}","version":1}]""")?
      let runner = Jobs.start(pool, json {
        namespace: "field_stats_fixture",
        queues: Map.from_list([(field_stats_queue(), 1)]),
        workers: workers,
        execution: "fresh_process",
        cron_interval_ms: 100
      }, handle)?
      while !Process.shutdown_requested() do
        Timer.sleep(20)
      end
      let _ = Jobs.stop(runner, 1000)?
      let _ = Jobs.join(runner)?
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
    "migrate" | "schedule" | "serve" ->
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
