from FieldStats import (
  FieldStatsDeletionAuthority,
  FieldStatsOutcome,
  FieldStatsProject,
  FieldStatsRefresh,
  FieldStatsWorker,
  cached_field_stats,
  refresh_field_stats
)
from Logs import ClickHouseLogReader

fn run() -> Unit!String do
  let pool = Pool.open(Env.get("STATS_PG", ""), 1, 1, 5000)?
  let reader = ClickHouseLogReader { endpoint: Env.get("STATS_CH", ""), user: "fixture_stats", password: "" }
  let source = FieldStatsDeletionAuthority {
    lock_head_sql: "SELECT epoch, deleted FROM public.fixture_deletion_authority WHERE project_id = $1::bigint FOR SHARE",
    read_records_sql: """
      SELECT rec_seq::text FROM public.fixture_deletion_records
      WHERE (project_id, epoch) = ($1::bigint, $2::bigint) LIMIT 1025
      """
  }
  let deletions = if Env.get("STATS_AUTHORITY", "") == "missing" do None else Some(source) end
  let worker = FieldStatsWorker { clickhouse: reader, deletions: deletions }
  let project = FieldStatsProject {
    org_id: Env.get("STATS_ORG", "00000000-0000-0000-0000-000000000001"),
    project_id: Option.ok_or(String.to_int(Env.get("STATS_PROJECT", "1")), "invalid project")?
  }
  case Env.get("STATS_COMMAND", "refresh") do
    "read" ->
      case cached_field_stats(pool, worker, project, Env.get("STATS_EVENT", "evt_Paid"))? do
        Some(stats) -> println(Json.encode(stats))
        None -> println("null")
      end
    _ ->
      let cutoff = Option.ok_or(String.to_int(Env.get("STATS_CUTOFF", "")), "invalid cutoff")?
      let outcomes = refresh_field_stats(pool, worker, FieldStatsRefresh { project: project, cutoff_ns: cutoff })?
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
  Pool.close(pool)
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
