from AlertEvaluator import evaluate_metric, initial_state, plan_metric
from AlertMetrics import day_ns, minute_ns
from AlertTypes import (
  Availability,
  Decision,
  Effect,
  InstanceState,
  MetricCondition,
  MetricObservation,
  MetricPlan,
  MetricRead,
  Progress,
  Window
)
from MetricRule import MetricRuleSource

pub type IncidentGrouping do
  PerRule
  PerInstance
end deriving(Eq)

pub type SeriesShape do
  Scalar
  Breakdown
end deriving(Eq)

pub struct BacktestInput do
  source :: MetricRuleSource
  grouping :: IncidentGrouping
  shape :: SeriesShape
  as_of_ns :: Int
  watermark_ns :: Option<Int>
end

pub type BacktestError do
  UnsupportedRule(String)
  MissingSeriesQuery
  InvalidTiming
  HistoryUnavailable(Availability)
  InvalidInstances
  InvalidWindow(String, Int)
  InvalidValues(String, Int)
end deriving(Eq)

pub struct HistoricalSeriesRequest do
  query :: Json
  measure :: String
  shape :: SeriesShape
  source_range :: Window
  last_horizon_ns :: Int
  first_horizon_ns :: Int
  cadence_ns :: Int
  window_ns :: Int
  window_count :: Int
  comparison_offset_ns :: Option<Int>
  max_instances :: Int
end

pub struct HistoricalWindow do
  horizon_ns :: Int
  current :: Option<Float>
  previous :: Option<Float>
end

pub struct HistoricalSeries do
  instance_key :: String
  windows :: List<HistoricalWindow>
end

pub struct IncidentOpening do
  horizon_ns :: Int
  instance_key :: String
  current :: Option<Float>
end deriving(Eq)

pub struct BacktestOutcome do
  openings :: List<IncidentOpening>
  reopen_count :: Int
  resolution_count :: Int
  instance_count :: Int
  windows_per_instance :: Int
  usable_observations :: Int
end deriving(Eq)

struct IncidentChange do
  horizon_ns :: Int
  instance_key :: String
  starts_firing :: Bool
  current :: Option<Float>
end

struct SeriesReplay do
  state :: InstanceState
  remaining :: List<HistoricalWindow>
  changes :: List<IncidentChange>
  usable :: Int
end

struct FingerprintState do
  firing_count :: Int
  resolved_at_ns :: Option<Int>
end

struct IncidentReplay do
  fingerprints :: Map<String, FingerprintState>
  openings :: List<IncidentOpening>
  reopens :: Int
  resolutions :: Int
end

## Plan one scoped fetch of exact half-open windows ending on the requested grid.
pub fn plan_metric_backtest(input :: BacktestInput) -> HistoricalSeriesRequest!BacktestError do
  let rule = input.source.rule
  case rule.condition do
    MetricCondition.Threshold(_, _, _) -> ()
    MetricCondition.Change(_, _, _, _) -> ()
    MetricCondition.Anomaly(_, _, _) -> return Err(BacktestError.UnsupportedRule("anomaly"))
    MetricCondition.Absence(_) -> return Err(BacktestError.UnsupportedRule("absence"))
    MetricCondition.IngestionStopped -> return Err(BacktestError.UnsupportedRule("ingestion_stopped"))
    MetricCondition.Quota(_) -> return Err(BacktestError.UnsupportedRule("quota"))
  end
  let (query, measure) = case (input.source.query, input.source.measure) do
    (Some(query), Some(measure)) when measure != "" -> (query, measure)
    _ -> return Err(BacktestError.MissingSeriesQuery)
  end
  let cadence = input.source.every_ns
  let minute = minute_ns()
  let day = day_ns()
  let span = 14 * day
  let max_window = 30 * day
  # Leave space below as_of for the replay, both windows, delay and minute rounding.
  if input.as_of_ns < -9_223_372_036_854_775_807 + span + 2 * max_window + day
    || !List.contains([minute, 5 * minute, 15 * minute, 60 * minute], cadence)
    || rule.window_ns <= 0
    || rule.window_ns > max_window
    || rule.hold_ns < 0
    || rule.hold_ns > max_window
    || rule.resolve_after_ns < 0
    || rule.resolve_after_ns > max_window
    || rule.delay_ns < 0
    || rule.delay_ns > 60 * minute do
    return Err(BacktestError.InvalidTiming)
  end
  let latest = case plan_metric(rule, initial_state(), 1, input.as_of_ns, input.watermark_ns) do
    MetricPlan.ReadMetric(read) -> read
    MetricPlan.HoldMetric(commit) -> return Err(BacktestError.HistoryUnavailable(commit.next.availability))
    MetricPlan.SkipMetric -> return Err(BacktestError.InvalidTiming)
  end
  let last_horizon = latest.current.until_ns
  let first_horizon = last_horizon - span + cadence
  let offset = Option.map(latest.previous, fn previous -> last_horizon - previous.until_ns end)
  let limit = case input.shape do
    SeriesShape.Scalar -> 1
    SeriesShape.Breakdown -> 50
  end
  Ok(HistoricalSeriesRequest {
    query: query,
    measure: measure,
    shape: input.shape,
    source_range: Window {
      from_ns: first_horizon - rule.window_ns - Option.unwrap_or(offset, 0),
      until_ns: last_horizon
    },
    last_horizon_ns: last_horizon,
    first_horizon_ns: first_horizon,
    cadence_ns: cadence,
    window_ns: rule.window_ns,
    window_count: span / cadence,
    comparison_offset_ns: offset,
    max_instances: limit
  })
end

fn replay_series(input :: BacktestInput,
  plan :: HistoricalSeriesRequest,
  slots :: List<Int>,
  series :: HistoricalSeries) -> SeriesReplay!BacktestError do
  if List.length(series.windows) > plan.window_count do
    return Err(BacktestError.InvalidWindow(series.instance_key, plan.last_horizon_ns))
  end
  let start = SeriesReplay {
    state: initial_state(),
    remaining: series.windows,
    changes: [],
    usable: 0
  }
  let final = List.reduce(slots,
    Ok(start),
    fn result, index do
      let replay = result?
      let horizon = plan.first_horizon_ns + index * plan.cadence_ns
      step_series(input, plan, series.instance_key, replay, horizon, index + 1)
    end)
  let replay = final?
  case replay.remaining do
    [] -> Ok(replay)
    extra :: _ -> Err(BacktestError.InvalidWindow(series.instance_key, extra.horizon_ns))
  end
end

fn step_series(input :: BacktestInput,
  plan :: HistoricalSeriesRequest,
  key :: String,
  replay :: SeriesReplay,
  horizon :: Int,
  attempt :: Int) -> SeriesReplay!BacktestError do
  let (current, previous, remaining) = case replay.remaining do
    sample :: rest when sample.horizon_ns == horizon -> (sample.current, sample.previous, rest)
    sample :: _ when sample.horizon_ns < horizon ->
      return Err(BacktestError.InvalidWindow(key, sample.horizon_ns))
    _ -> (None, None, replay.remaining)
  end
  if !Option.unwrap_or(Option.map(current, finite), true)
    || !Option.unwrap_or(Option.map(previous, finite), true) do
    return Err(BacktestError.InvalidValues(key, horizon))
  end
  let observation = case (plan.comparison_offset_ns, current, previous) do
    (None, _, Some(_)) -> return Err(BacktestError.InvalidValues(key, horizon))
    (None, Some(value), None) -> MetricObservation.Scalar(value)
    (Some(_), Some(value), Some(prior)) -> MetricObservation.Compared(value, prior)
    _ -> MetricObservation.NoRows
  end
  let window = Window { from_ns: horizon - plan.window_ns, until_ns: horizon }
  let read = MetricRead {
    expected_attempt: replay.state.last_attempt,
    attempt: attempt,
    current: window,
    previous: Option.map(plan.comparison_offset_ns,
      fn offset -> Window { from_ns: window.from_ns - offset, until_ns: horizon - offset } end)
  }
  case evaluate_metric(input.source.rule, replay.state, read, Ok(observation)) do
    Decision.Apply(commit) ->
      case commit.progress do
        Progress.MetricThrough(_) ->
          let changes = List.reduce(commit.effects,
            replay.changes,
            fn changes, effect -> case effect do
              Effect.Fired(_, _) | Effect.Reopened(_, _) ->
                List.append(changes,
                  IncidentChange {
                    horizon_ns: horizon,
                    instance_key: key,
                    starts_firing: true,
                    current: current
                  })
              Effect.Recovered(_) ->
                List.append(changes,
                  IncidentChange {
                    horizon_ns: horizon,
                    instance_key: key,
                    starts_firing: false,
                    current: current
                  })
              _ -> changes
            end end)
          let usable = case observation do
            MetricObservation.NoRows -> replay.usable
            _ -> replay.usable + 1
          end
          Ok(SeriesReplay {
            state: commit.next,
            remaining: remaining,
            changes: changes,
            usable: usable
          })
        _ -> Err(BacktestError.InvalidValues(key, horizon))
      end
    Decision.NoChange -> Err(BacktestError.InvalidWindow(key, horizon))
  end
end

fn finite(value :: Float) -> Bool do
  value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308
end

fn compare_changes(a :: IncidentChange, b :: IncidentChange) -> Int do
  if a.horizon_ns != b.horizon_ns do
    return a.horizon_ns - b.horizon_ns
  end
  # Join before recovery at a shared horizon so a handoff keeps the incident open.
  if a.starts_firing != b.starts_firing do
    return if a.starts_firing do
      -1
    else
      1
    end
  end
  if a.instance_key == b.instance_key do
    0
  else if a.instance_key < b.instance_key do
    -1
  else
    1
  end
end

fn apply_incident(grouping :: IncidentGrouping,
  replay :: IncidentReplay,
  change :: IncidentChange) -> IncidentReplay do
  let key = case grouping do
    IncidentGrouping.PerRule -> ""
    IncidentGrouping.PerInstance -> change.instance_key
  end
  let state = if Map.has_key(replay.fingerprints, key) do
    Map.get(replay.fingerprints, key)
  else
    FingerprintState { firing_count: 0, resolved_at_ns: None }
  end
  if change.starts_firing do
    let next = FingerprintState { firing_count: state.firing_count + 1, resolved_at_ns: None }
    let replay = %{replay | fingerprints: Map.put(replay.fingerprints, key, next)}
    if state.firing_count > 0 do
      return replay
    end
    case state.resolved_at_ns do
      Some(at) when change.horizon_ns - at <= 30 * minute_ns() ->
        %{replay | reopens: replay.reopens + 1}
      _ ->
        let opening = IncidentOpening {
          horizon_ns: change.horizon_ns,
          instance_key: change.instance_key,
          current: change.current
        }
        %{replay | openings: List.append(replay.openings, opening)}
    end
  else
    let count = state.firing_count - 1
    let resolved_at = if count == 0 do
      Some(change.horizon_ns)
    else
      None
    end
    let next = FingerprintState { firing_count: count, resolved_at_ns: resolved_at }
    let resolutions = if count == 0 do
      replay.resolutions + 1
    else
      replay.resolutions
    end
    %{replay | fingerprints: Map.put(replay.fingerprints, key, next), resolutions: resolutions}
  end
end

## Replay one complete authorized fetch. A missing window is a successful empty result.
pub fn replay_metric_backtest(input :: BacktestInput,
  series :: List<HistoricalSeries>) -> BacktestOutcome!BacktestError do
  let plan = plan_metric_backtest(input)?
  if List.length(series) > plan.max_instances do
    return Err(BacktestError.InvalidInstances)
  end
  let instances = case (plan.shape, series) do
    (SeriesShape.Scalar, []) -> [HistoricalSeries { instance_key: "", windows: [] }]
    (SeriesShape.Scalar, [only]) when only.instance_key == "" -> series
    (SeriesShape.Scalar, _) -> return Err(BacktestError.InvalidInstances)
    (SeriesShape.Breakdown, _) -> series
  end
  let keys = List.map(instances, fn instance -> instance.instance_key end)
  if Set.size(Set.from_list(keys)) != List.length(keys)
    || List.any(keys, fn key -> Bytes.length(Bytes.from_utf8(key)) > 1024 end) do
    return Err(BacktestError.InvalidInstances)
  end
  let slots = Range.to_list(0..plan.window_count)
  let results = for instance in instances do
    replay_series(input, plan, slots, instance)?
  end
  let changes = List.sort(List.flat_map(results, fn result -> result.changes end), compare_changes)
  let start = IncidentReplay { fingerprints: Map.new(), openings: [], reopens: 0, resolutions: 0 }
  let result = List.reduce(changes,
    start,
    fn replay, change -> apply_incident(input.grouping, replay, change) end)
  Ok(BacktestOutcome {
    openings: result.openings,
    reopen_count: result.reopens,
    resolution_count: result.resolutions,
    instance_count: List.length(instances),
    windows_per_instance: plan.window_count,
    usable_observations: List.reduce(results, 0, fn count, series -> count + series.usable end)
  })
end
