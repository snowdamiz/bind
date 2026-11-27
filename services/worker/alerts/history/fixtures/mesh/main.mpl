from AlertBatch.AlertBatch import RollupSource
from AlertTypes import Availability
from History.Reader import (
  HistoryCoverage,
  HistoryError,
  HistoryRange,
  HistorySource,
  read_metric_history
)
from Logs import ClickHouseLogReader
from MetricBacktest import (
  BacktestError,
  BacktestInput,
  IncidentGrouping,
  SeriesShape,
  replay_metric_backtest
)
from MetricRule import decode_metric_rule
from QueryRelation import QueryWindow

fn require<T>(value :: T!String) -> T do
  case value do
    Ok(result) -> result
    Err(error) ->
      panic(error)
      require(value)
  end
end

fn env_int(name :: String) -> Int do
  require(Option.ok_or(String.to_int(Env.get(name, "")), "Expected integer fixture input: #{name}"))
end

fn show(value :: Option<Float>) -> String do
  case value do
    Some(number) -> Float.to_string(number)
    None -> "null"
  end
end

fn failure(error :: HistoryError) -> String do
  case error do
    PlanRefused(BacktestError.HistoryUnavailable(Availability.StaleWatermark)) -> "stale-watermark"
    PlanRefused(BacktestError.HistoryUnavailable(Availability.MissingWatermark)) -> "missing-watermark"
    PlanRefused(_) -> "plan-refused"
    QueryRefused(reason) -> "query-refused|#{reason}"
    AuthorityUnavailable -> "authority-unavailable"
    ProjectDeleted -> "project-deleted"
    UnverifiedHistory -> "unverified-history"
    AuthorityChanged -> "authority-changed"
    TooManyInstances -> "too-many-instances"
    ReadFailed(reason) -> "read-failed|#{reason}"
  end
end

fn attest(range :: HistoryRange) -> Option<HistoryCoverage> do
  let expected_source = Env.get("FIXTURE_SOURCE", "")
  let source = case range.source do
    HistorySource.Logs -> "logs"
    HistorySource.Events(events) -> String.join(events, ",")
    HistorySource.Rollup(RollupSource.TemplateCounts) -> "template-counts"
    HistorySource.Rollup(RollupSource.EventActors) -> "event-actors"
  end
  let window :: QueryWindow = range.window
  if range.project_id != env_int("FIXTURE_PROJECT")
    || source != expected_source
    || window.from_ns != env_int("FIXTURE_FROM")
    || window.until_ns != env_int("FIXTURE_UNTIL") do
    panic("Unexpected history authority scope")
  end
  case File.read(Env.get("FIXTURE_REVISION", "")) do
    Ok(revision) -> Some(HistoryCoverage {
      revision: revision,
      retained_from_ns: env_int("FIXTURE_RETAINED_FROM"),
      complete_until_ns: env_int("FIXTURE_COMPLETE_UNTIL"),
      settled_watermark_ns: env_int("FIXTURE_SETTLED"),
      template_event_counts_current: Env.get("FIXTURE_EVENT_CURRENT", "yes") == "yes"
    })
    Err(_) -> None
  end
end

fn main() do
  let pool = require(Pool.open(Env.get("FIXTURE_POSTGRES", ""), 1, 1, 3000))
  let source = require(decode_metric_rule(Env.get("FIXTURE_RULE", "")))
  let shape = if Env.get("FIXTURE_SHAPE", "scalar") == "breakdown" do
    SeriesShape.Breakdown
  else
    SeriesShape.Scalar
  end
  let watermark = String.to_int(Env.get("FIXTURE_WATERMARK", ""))
  let input = BacktestInput {
    source: source,
    grouping: IncidentGrouping.PerInstance,
    shape: shape,
    as_of_ns: env_int("FIXTURE_AS_OF"),
    watermark_ns: watermark
  }
  let reader = ClickHouseLogReader {
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""),
    user: Env.get("FIXTURE_USER", ""),
    password: ""
  }
  case read_metric_history(reader,
    pool,
    Env.get("FIXTURE_ORG", ""),
    env_int("FIXTURE_PROJECT"),
    input,
    attest) do
    Ok(result) ->
      let outcome = case replay_metric_backtest(input, result.series) do
        Ok(value) -> value
        Err(_) -> panic("Historical result was rejected by the replay")
      end
      println("ok|#{result.deletion_epoch}|#{outcome.usable_observations}")
      for instance in result.series do
        println("key|#{instance.instance_key}")
        for cell in instance.windows do
          println("cell|#{cell.horizon_ns}|#{show(cell.current)}|#{show(cell.previous)}")
        end
      end
      ()
    Err(error) -> println(failure(error))
  end
  Pool.close(pool)
end
