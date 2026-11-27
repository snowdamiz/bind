from EventRollups import (
  RollupOutcome,
  RollupProject,
  read_settled_watermark,
  refresh_dirty_event_rollups,
  refresh_event_rollup_bucket,
  stage_event_rollup_minute
)
from EventVisibility import read_event_visibility

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn report(result :: RollupOutcome!String) -> Unit do
  case result do
    Ok(Refreshed) -> println("refreshed")
    Ok(StaleRevision) -> println("stale")
    Ok(StaleDeletion) -> println("stale deletion")
    Ok(WaitingForWatermark) -> println("waiting")
    Ok(WriteReserved) -> println("reserved")
    Err(reason) -> println("error #{reason}")
  end
end

fn exercise(pool :: PoolHandle, watermark :: Int) -> Unit!String do
  let target = RollupProject {
    org_id: Env.get("FIXTURE_ORG", "00000000-0000-0000-0000-000000000001"),
    project_id: Env.get_int("FIXTURE_PROJECT", 1),
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""),
    user: "fixture_worker",
    password: "",
    insert_quorum: 1
  }
  case Env.get("FIXTURE_MODE", "") do
    "stage" ->
      let count = stage_event_rollup_minute(pool,
        target,
        watermark,
        Env.get_int("FIXTURE_MINUTE", 0))?
      println("staged #{count}")
    "drain" ->
      let results = refresh_dirty_event_rollups(pool, target, watermark)?
      for result in results do
        report(result.outcome)
      end
      ()
    "one" ->
      let snapshot = read_event_visibility(pool, target.org_id, target.project_id)?
      let env = Env.get("FIXTURE_ENV", "")
      let bucket = Option.ok_or(List.find(snapshot.dirty, fn entry -> entry.env == env end),
        "fixture bucket missing")?
      report(refresh_event_rollup_bucket(pool, target, watermark, snapshot, bucket))
    _ -> return Err("invalid fixture mode")
  end
  Ok(())
end

fn main() do
  let worker = require(Pool.open(Env.get("FIXTURE_WORKER_DATABASE", ""), 1, 1, 3000))
  let watermark = require(read_settled_watermark(worker, 7))
  let result = exercise(worker, watermark)
  Pool.close(worker)
  require(result)
end
