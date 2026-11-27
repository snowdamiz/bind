from AlertMetrics import day_ns, minute_ns
from AlertTypes import (
  Availability,
  ChangeOffset,
  Comparison,
  Direction,
  MetricCondition,
  NoDataPolicy,
  Window
)
from MetricBacktest import (
  BacktestError,
  BacktestInput,
  HistoricalSeries,
  HistoricalSeriesRequest,
  HistoricalWindow,
  IncidentGrouping,
  IncidentOpening,
  SeriesShape,
  plan_metric_backtest,
  replay_metric_backtest
)
from MetricRule import decode_metric_rule

fn require<T>(result :: T!BacktestError) -> T do
  case result do
    Ok(value) -> value
    Err(_) ->
      panic("backtest failed")
      require(result)
  end
end

fn expect_error<T>(result :: T!BacktestError, expected :: BacktestError) do
  case result do
    Err(error) -> assert(error == expected)
    Ok(_) -> panic("expected the backtest to reject input")
  end
end

fn threshold() -> BacktestInput do
  let source = case decode_metric_rule("""
    {"spec_version":1,"type":"threshold","condition":{"measure":"log_count","op":"gt",
    "value":10,"resolve_value":5},"query":{"builtin":"log_count"},"window":"5m","every":"5m",
    "delay":"60s","for":"0s","resolve_after":"0s","no_data":"keep"}
    """) do
    Ok(value) -> value
    Err(message) -> panic(message)
  end
  let now = 30_000_000 * minute_ns() + 20_000_000_000
  BacktestInput {
    source: source,
    grouping: IncidentGrouping.PerRule,
    shape: SeriesShape.Scalar,
    as_of_ns: now,
    watermark_ns: Some(now)
  }
end

fn horizon(plan :: HistoricalSeriesRequest, index :: Int) -> Int do
  plan.first_horizon_ns + index * plan.cadence_ns
end

fn sample(plan :: HistoricalSeriesRequest, index :: Int, value :: Float) -> HistoricalWindow do
  HistoricalWindow { horizon_ns: horizon(plan, index), current: Some(value), previous: None }
end

fn series(key :: String, windows :: List<HistoricalWindow>) -> HistoricalSeries do
  HistoricalSeries { instance_key: key, windows: windows }
end

test("history has exactly fourteen days of cadence slots and clamps to the late-data horizon") do
  let input = threshold()
  let minute = minute_ns()
  let latest = 29_999_999 * minute
  let plan = require(plan_metric_backtest(input))
  assert_eq(plan.measure, "log_count")
  assert_eq(plan.last_horizon_ns, latest)
  assert_eq(plan.first_horizon_ns, latest - 14 * day_ns() + 5 * minute)
  assert_eq(plan.window_count, 4_032)
  assert_eq(horizon(plan, plan.window_count - 1), latest)
  assert(plan.source_range == Window { from_ns: latest - 14 * day_ns(), until_ns: latest })
  let minute_plan = require(plan_metric_backtest(%{input |
    source: %{input.source | every_ns: minute}
  }))
  assert_eq(minute_plan.window_count, 20_160)
  let clamped = require(plan_metric_backtest(%{input |
    watermark_ns: Some(input.as_of_ns - 5 * minute)
  }))
  assert_eq(clamped.last_horizon_ns, 29_999_995 * minute)
  let negative = require(plan_metric_backtest(%{input | as_of_ns: 1, watermark_ns: Some(1)}))
  assert_eq(negative.last_horizon_ns, -minute)
  expect_error(plan_metric_backtest(%{input | watermark_ns: Some(input.as_of_ns - 5 * minute - 1)}),
    BacktestError.HistoryUnavailable(Availability.StaleWatermark))
  expect_error(plan_metric_backtest(%{input | watermark_ns: None}),
    BacktestError.HistoryUnavailable(Availability.MissingWatermark))
  let edge = require(replay_metric_backtest(input,
    [series("", [sample(plan, plan.window_count - 1, 11.0)])]))
  let opening :: IncidentOpening = List.head(edge.openings)
  assert_eq(opening.horizon_ns, latest)
end

test("threshold reuses native hold, hysteresis, and recovery through sparse windows") do
  let input = threshold()
  let rule = %{input.source.rule | hold_ns: 10 * minute_ns(), resolve_after_ns: 5 * minute_ns()}
  let input = %{input | source: %{input.source | rule: rule}}
  let plan = require(plan_metric_backtest(input))
  let result = require(replay_metric_backtest(input,
    [
      series("",
        [
          sample(plan, 0, 11.0),
          sample(plan, 2, 11.0),
          sample(plan, 3, 11.0),
          sample(plan, 4, 11.0),
          sample(plan, 5, 5.0),
          sample(plan, 6, 4.0),
          sample(plan, 7, 5.0),
          sample(plan, 8, 4.0),
          sample(plan, 9, 4.0)
        ])
    ]))
  assert_eq(List.map(result.openings, fn(opening :: IncidentOpening) -> opening.horizon_ns end),
    [horizon(plan, 4)])
  assert_eq(result.resolution_count, 1)
  assert_eq(result.usable_observations, 9)
  assert_eq(result.windows_per_instance, plan.window_count)
end

test("zero is a usable low value and a missing row follows the configured policy") do
  let input = threshold()
  let rule = %{input.source.rule | condition: MetricCondition.Threshold(Comparison.Less, 1.0, 1.0)}
  let keep = %{input | source: %{input.source | rule: rule}}
  let recover = %{keep | source: %{keep.source | rule: %{rule | no_data: NoDataPolicy.Recover}}}
  let plan = require(plan_metric_backtest(keep))
  let values = [series("", [sample(plan, 1, 0.0)])]
  let kept = require(replay_metric_backtest(keep, values))
  let recovered = require(replay_metric_backtest(recover, values))
  let empty = require(replay_metric_backtest(recover, []))
  let opening :: IncidentOpening = List.head(kept.openings)
  assert_eq(opening.horizon_ns, horizon(plan, 1))
  assert(opening.current == Some(0.0))
  assert_eq(kept.resolution_count, 0)
  assert(kept.openings == recovered.openings)
  assert_eq(recovered.resolution_count, 1)
  assert_eq(recovered.usable_observations, 1)
  assert_eq(empty.instance_count, 1)
  assert_eq(empty.usable_observations, 0)
  assert(empty.openings == [])
end

test("change requests exact shifted windows and distinguishes zero prior from missing prior") do
  let input = threshold()
  let width = 7 * minute_ns() + 1_000_000_000
  for (offset, shift) in [
    (ChangeOffset.Window, width),
    (ChangeOffset.Day, day_ns()),
    (ChangeOffset.Week, 7 * day_ns())
  ] do
    let rule = %{input.source.rule |
      window_ns: width,
      condition: MetricCondition.Change(offset, Direction.Up, 50.0, 1.0)
    }
    let input = %{input | source: %{input.source | rule: rule}}
    let plan = require(plan_metric_backtest(input))
    assert_eq(plan.comparison_offset_ns, Some(shift))
    assert_eq(plan.window_ns, width)
    let range :: Window = plan.source_range
    assert_eq(range.from_ns, plan.first_horizon_ns - width - shift)
    let result = require(replay_metric_backtest(input,
      [
        series("",
          [
            sample(plan, 0, 100.0),
            %{sample(plan, 1, 10.0) | previous: Some(0.0)},
            %{sample(plan, 2, 10.0) | current: None, previous: Some(0.0)},
            %{sample(plan, 3, 10.0) | previous: Some(10.0)}
          ])
      ]))
    assert_eq(result.usable_observations, 2)
    assert_eq(List.map(result.openings, fn(opening :: IncidentOpening) -> opening.horizon_ns end),
      [horizon(plan, 1)])
    assert_eq(result.resolution_count, 1)
    ()
  end
end

test("group joins precede same-time recoveries and a new instance can reopen the last resolved fingerprint") do
  let input = %{threshold() | shape: SeriesShape.Breakdown}
  let plan = require(plan_metric_backtest(input))
  let a = series("a", [sample(plan, 0, 11.0), sample(plan, 2, 0.0), sample(plan, 17, 12.0)])
  let b = series("b", [sample(plan, 2, 12.0), sample(plan, 3, 0.0)])
  let c = series("c", [sample(plan, 9, 13.0), sample(plan, 10, 0.0)])
  let z = series("z", [sample(plan, 0, 14.0), sample(plan, 1, 0.0)])
  let values = [z, c, b, a]
  let grouped = require(replay_metric_backtest(input, values))
  assert(grouped == require(replay_metric_backtest(input, List.reverse(values))))
  assert_eq(List.map(grouped.openings, fn(opening :: IncidentOpening) -> opening.horizon_ns end),
    [horizon(plan, 0), horizon(plan, 17)])
  assert_eq(List.map(grouped.openings, fn(opening :: IncidentOpening) -> opening.instance_key end),
    ["a", "a"])
  assert_eq(grouped.reopen_count, 1)
  assert_eq(grouped.resolution_count, 2)
  let independent = require(replay_metric_backtest(%{input |
      grouping: IncidentGrouping.PerInstance
    },
    values))
  assert_eq(List.map(independent.openings,
      fn(opening :: IncidentOpening) -> opening.instance_key end),
    ["a", "z", "b", "c", "a"])
  assert_eq(independent.reopen_count, 0)
  assert_eq(independent.resolution_count, 4)
end

test("an instance refire exactly thirty minutes after recovery reopens its incident") do
  let input = %{threshold() | grouping: IncidentGrouping.PerInstance}
  let plan = require(plan_metric_backtest(input))
  let result = require(replay_metric_backtest(input,
    [
      series("",
        [
          sample(plan, 0, 11.0),
          sample(plan, 1, 0.0),
          sample(plan, 7, 11.0),
          sample(plan, 8, 0.0),
          sample(plan, 15, 11.0)
        ])
    ]))
  assert_eq(result.reopen_count, 1)
  assert_eq(result.resolution_count, 2)
  assert_eq(List.map(result.openings, fn(opening :: IncidentOpening) -> opening.horizon_ns end),
    [horizon(plan, 0), horizon(plan, 15)])
end

test("opening counts distinguish both sides of the suggestion and warning thresholds") do
  let input = threshold()
  let hourly = %{input | source: %{input.source | every_ns: 60 * minute_ns()}}
  let plan = require(plan_metric_backtest(hourly))
  for count in [3, 4, 10, 11] do
    let samples = for index in 0..(2 * count) do
      sample(plan,
        index,
        if index % 2 == 0 do
          11.0
        else
          0.0
        end)
    end
    let result = require(replay_metric_backtest(hourly, [series("", samples)]))
    assert_eq(List.length(result.openings), count)
    assert_eq(result.reopen_count, 0)
    assert_eq(result.resolution_count, count)
    ()
  end
end

test("unsupported rules report their kind before requesting history") do
  let input = threshold()
  for (kind, condition) in [
    ("anomaly", MetricCondition.Anomaly(Direction.Up, 3.0, 0.0)),
    ("absence", MetricCondition.Absence(day_ns())),
    ("ingestion_stopped", MetricCondition.IngestionStopped),
    ("quota", MetricCondition.Quota([80, 100]))
  ] do
    let rule = %{input.source.rule | condition: condition}
    let changed = %{input | source: %{input.source | rule: rule}}
    expect_error(plan_metric_backtest(changed), BacktestError.UnsupportedRule(kind))
  end
  expect_error(plan_metric_backtest(%{input | source: %{input.source | query: None}}),
    BacktestError.MissingSeriesQuery)
  expect_error(plan_metric_backtest(%{input | source: %{input.source | every_ns: 0}}),
    BacktestError.InvalidTiming)
end

test("replay rejects duplicate instances, excess groups and invalid or unordered windows") do
  let input = threshold()
  let plan = require(plan_metric_backtest(input))
  let first = sample(plan, 0, 11.0)
  let second = sample(plan, 1, 12.0)
  let groups = %{input | shape: SeriesShape.Breakdown}
  expect_error(replay_metric_backtest(input, [series("a", [])]), BacktestError.InvalidInstances)
  expect_error(replay_metric_backtest(groups, [series("a", []), series("a", [])]),
    BacktestError.InvalidInstances)
  let too_many = for index in 0..51 do
    series("key#{index}", [])
  end
  expect_error(replay_metric_backtest(groups, too_many), BacktestError.InvalidInstances)
  expect_error(replay_metric_backtest(input, [series("", [second, first])]),
    BacktestError.InvalidWindow("", first.horizon_ns))
  expect_error(replay_metric_backtest(input, [series("", [first, first])]),
    BacktestError.InvalidWindow("", first.horizon_ns))
  for at in [
    first.horizon_ns - plan.cadence_ns,
    first.horizon_ns + 1,
    plan.last_horizon_ns + plan.cadence_ns
  ] do
    expect_error(replay_metric_backtest(input, [series("", [%{first | horizon_ns: at}])]),
      BacktestError.InvalidWindow("", at))
  end
  expect_error(replay_metric_backtest(input, [series("", [%{first | previous: Some(1.0)}])]),
    BacktestError.InvalidValues("", first.horizon_ns))
  let invalid = case String.to_float("inf") do
    Some(value) -> value
    None -> panic("expected a non-finite test value")
  end
  expect_error(replay_metric_backtest(input, [series("", [%{first | current: Some(invalid)}])]),
    BacktestError.InvalidValues("", first.horizon_ns))
end
