from AlertBatch.AlertBatch import (
  AlertMetric, AlertObservation, AlertRead, AlertReadOutcome, BaseSource, FallbackReason, HoldReason,
  MetricValue, RollupAuthority, RollupCoverage, RollupRange, read_alert_rollups
)
from DeletionJournal import read_project_deletions
from Logs import ClickHouseLogReader

fn read(key :: String, metric :: AlertMetric, start :: Int, scope :: List<(String, String)>,
  groups :: List<String>) -> AlertRead do
  AlertRead { key: key, metric: metric, from_ns: start, horizon_ns: start + 120_000_000_000,
    delay_ns: 300_000_000_000, scope: scope, groups: groups }
end

fn value(cell :: MetricValue) -> String do
  case cell do
    Count(count) -> U64.to_string(count)
    Percent(number) -> "#{number}"
  end
end

fn outcome(result :: AlertReadOutcome) -> String do
  case result do
    RollupRead(epoch, Scalar(None)) -> "#{epoch}:none"
    RollupRead(epoch, Scalar(Some(cell))) -> "#{epoch}:#{value(cell)}"
    RollupRead(epoch, Breakdown(groups)) ->
      let rows = for entry in groups do "#{String.join(entry.keys, "/")}=#{value(entry.value)}" end
      "#{epoch}:#{String.join(rows, ",")}"
    BaseRead(source, reason) -> "base:#{source}:#{reason}"
    Hold(reason) -> "hold:#{reason}"
    ReadFailed(error) -> "failed:#{error}"
  end
end

fn exercise(pool :: PoolHandle) -> Unit!String do
  let mode = Env.get("FIXTURE_MODE", "")
  let endpoint = Env.get("FIXTURE_CLICKHOUSE", "")
  let revision_path = Env.get("FIXTURE_REVISION", "")
  let literal = Result.map_err(File.read(Env.get("FIXTURE_LITERAL_FILE", "")), fn _ -> "missing fixture literal" end)?
  let project = Option.ok_or(String.to_int(Env.get("FIXTURE_PROJECT", "")), "missing project")?
  let start = Option.ok_or(String.to_int(Env.get("FIXTURE_START", "")), "missing start")?
  let org = Env.get("FIXTURE_ORG", "")
  let user = Env.get("FIXTURE_USER", "fixture_eval")
  let reader = ClickHouseLogReader { endpoint: endpoint, user: user, password: "" }
  let prod = [("env", "production")]
  let api = prod ++ [("service", "api")]
  let max = "18446744073709551615"
  let count = read("logs", LogCount, start, api, [])
  let events = read("events", EventCount, start, prod, [])
  let actors = read("actors", ActiveActors, start, prod, [])
  let cases = [
    count, events, actors,
    read("actors_miss", ActiveActors, start, [("event", "18446744073709551614")], []),
    read("actors_exact", ActiveActors, start, [("event", max)], []),
    read("errors", ErrorCount, start, api, []),
    read("events_exact", EventCount, start, [("event", max)], []),
    read("events_zero_id", EventCount, start, [("event", "0")], []),
    read("hostile", LogCount, start, [("env", literal)], []),
    read("miss", LogCount, start, [("env", "missing")], []),
    read("wide_count", LogCount, start, [("env", "wide")], []),
    read("rate", ErrorRate, start, List.reverse(api), []),
    read("zero_errors", ErrorCount, start, api ++ [("severity", "9")], []),
    read("zero_rate", ErrorRate, start, api ++ [("severity", "9")], []),
    read("prior", ErrorCount, start - 120_000_000_000, api, []),
    %{read("short", LogCount, start + 60_000_000_000, api, []) | horizon_ns: start + 120_000_000_000},
    read("by_event", ErrorCount, start, api, ["event"]),
    read("by_actor_event", ActiveActors, start, prod, ["event", "env"]),
    read("top_50", LogCount, start, [("service", "rank")], ["env"]),
    read("empty_groups", ErrorRate, start, [("env", "missing")], ["service"])
  ]
  let reads = case mode do
    "batch" -> cases
    "reverse" -> List.reverse(cases)
    "foreign" -> [actors, count]
    "event_unverified" -> [count, events]
    "fallbacks" -> [
      %{actors | key: "actors_young", delay_ns: 299_999_999_999},
      %{actors | key: "actors_service", scope: api},
      %{events | key: "events_release", scope: [("release", "v1")]},
      %{events | key: "bad_id", scope: [("event", "18446744073709551616")]},
      %{count | key: "partial", from_ns: start + 1},
      %{count | key: "ir", metric: OtherQuery}
    ]
    "binding_budget" -> for index in 0..16 do
      let literal = String.join(for _ in 0..34 do "literal" end, "") <> "#{index}"
      %{count | key: "budget#{index}", scope: [("service", literal)]}
    end
    "short_watermark" -> [actors]
    "journal" -> [count, events, actors]
    _ -> [count]
  end
  let observations = read_alert_rollups(reader, project, reads, fn range do
    let deletion = read_project_deletions(pool, org, range.project_id)?
    let revision = Result.map_err(File.read(revision_path), fn _ -> "missing fixture coverage revision" end)?
    let watermark = range.horizon_ns + 180_000_000_000
    let coverage = if mode == "unpublished" do None else Some(RollupCoverage {
      revision: revision, template_event_counts_current: mode != "event_unverified"
    }) end
    Ok(RollupAuthority { deletion: deletion, coverage: coverage,
      watermark_ns: if mode == "short_watermark" do watermark - 1 else watermark end })
  end)?
  for result in observations do
    println("#{result.key}|#{outcome(result.outcome)}")
  end
  Ok(())
end

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn main() do
  let pool = require(Pool.open(Env.get("FIXTURE_POSTGRES", ""), 1, 1, 3000))
  let result = exercise(pool)
  Pool.close(pool)
  require(result)
end
