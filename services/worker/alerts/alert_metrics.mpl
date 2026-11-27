from AlertTypes import (
  Availability,
  Comparison,
  Direction,
  MetricCondition,
  MetricObservation,
  MetricRule,
  NoDataPolicy,
  WorkerError
)

pub type Evidence do
  Breach(Option<Int>)
  QuietSince(Int, Int)
  Recovery
  Neutral
  Hold(Availability)
end

pub fn minute_ns() -> Int do
  60_000_000_000
end

pub fn day_ns() -> Int do
  1_440 * minute_ns()
end

fn finite(value :: Float) -> Bool do
  value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308
end

fn absolute(value :: Float) -> Float do
  if value < 0.0 do
    -value
  else
    value
  end
end

fn direction_matches(direction :: Direction, up :: Bool) -> Bool do
  case direction do
    Direction.Up -> up
    Direction.Down -> !up
    Direction.Either -> true
  end
end

fn threshold(op :: Comparison, value :: Float, fire :: Float, recover :: Float) -> Evidence do
  let (above, firing) = case op do
    Comparison.Greater -> (true, value > fire)
    Comparison.AtLeast -> (true, value >= fire)
    Comparison.Less -> (false, value < fire)
    Comparison.AtMost -> (false, value <= fire)
  end
  if firing do
    return Evidence.Breach(None)
  end
  if fire == recover || (above && value < recover) || (!above && value > recover) do
    Evidence.Recovery
  else
    Evidence.Neutral
  end
end

fn change(direction :: Direction,
  pct :: Float,
  minimum :: Float,
  value :: Float,
  prior :: Float) -> Evidence do
  let delta = absolute(value - prior)
  if value == prior || delta <= minimum || !direction_matches(direction, value > prior) do
    return Evidence.Recovery
  end
  if prior == 0.0 do
    return Evidence.Breach(None)
  end
  let fraction = if finite(delta) do
    delta / absolute(prior)
  else
    absolute(value / prior - 1.0)
  end
  if fraction > pct / 100.0 do
    Evidence.Breach(None)
  else
    Evidence.Recovery
  end
end

fn outside_band(value :: Float, p25 :: Float, p75 :: Float, k :: Float) -> (Bool, Bool) do
  if k == 0.0 do
    return (value < p25, value > p75)
  end
  let iqr = p75 - p25
  let below = p25 - value
  let above = value - p75
  if finite(iqr) && finite(below) && finite(above) do
    let spread = k * iqr
    return (below > spread, above > spread)
  end
  # Halving all endpoints keeps even an interquartile range spanning both float extremes finite.
  let half_iqr = p75 / 2.0 - p25 / 2.0
  let spread = k * half_iqr
  (p25 / 2.0 - value / 2.0 > spread, value / 2.0 - p75 / 2.0 > spread)
end

fn anomaly(direction :: Direction,
  k :: Float,
  minimum :: Float,
  value :: Float,
  history_ns :: Int,
  p25 :: Float,
  p50 :: Float,
  p75 :: Float) -> Evidence do
  let factor = if history_ns < 7 * day_ns() do
    4.0
  else
    k
  end
  let (below, above) = outside_band(value, p25, p75, factor)
  if ((below && direction_matches(direction, false))
    || (above && direction_matches(direction, true)))
    && absolute(value - p50) > minimum do
    return Evidence.Breach(None)
  end
  let narrower = if factor > 1.0 do
    factor - 1.0
  else
    0.0
  end
  let (below, above) = outside_band(value, p25, p75, narrower)
  if below || above do
    Evidence.Neutral
  else
    Evidence.Recovery
  end
end

fn silence(last_seen :: Int, horizon :: Int, required_ns :: Int) -> Evidence do
  let fresh_span = if required_ns < minute_ns() do
    required_ns
  else
    minute_ns()
  end
  if last_seen >= horizon - fresh_span do
    Evidence.Recovery
  else
    Evidence.QuietSince(last_seen, required_ns)
  end
end

fn no_rows(policy :: NoDataPolicy) -> Evidence do
  case policy do
    NoDataPolicy.Keep -> Evidence.Hold(Availability.Ready)
    NoDataPolicy.Recover -> Evidence.Recovery
  end
end

pub fn metric_evidence(rule :: MetricRule,
  horizon :: Int,
  observation :: MetricObservation) -> Result<Evidence, WorkerError> do
  case (rule.condition, observation) do
    (MetricCondition.Threshold(op, fire, recover), MetricObservation.Scalar(value)) when finite(value) ->
      Ok(threshold(op, value, fire, recover))
    (MetricCondition.Change(_, direction, pct, minimum), MetricObservation.Compared(value, prior)) when finite(value)
      && finite(prior) -> Ok(change(direction, pct, minimum, value, prior))
    (MetricCondition.Anomaly(direction, k, minimum), MetricObservation.WithBaseline(value, baseline)) when baseline.history_ns >= day_ns()
      && finite(value)
      && finite(baseline.p25)
      && finite(baseline.p50)
      && finite(baseline.p75)
      && baseline.p25 <= baseline.p50
      && baseline.p50 <= baseline.p75 ->
      Ok(anomaly(direction,
        k,
        minimum,
        value,
        baseline.history_ns,
        baseline.p25,
        baseline.p50,
        baseline.p75))
    (MetricCondition.Anomaly(_, _, _), MetricObservation.AnomalyHistoryTooShort(history)) when history >= 0
      && history < day_ns() -> Ok(Evidence.Hold(Availability.BaselineUnarmed))
    (MetricCondition.Absence(lookback), MetricObservation.AbsenceActivity(last_seen)) ->
      case last_seen do
        None -> Ok(Evidence.Neutral)
        Some(last) when last >= horizon - lookback && last < horizon ->
          let required = if rule.hold_ns == 0 do
            rule.window_ns
          else
            rule.hold_ns
          end
          Ok(silence(last, horizon, required))
        _ -> Err(WorkerError.InvalidObservation)
      end
    (MetricCondition.IngestionStopped, MetricObservation.IngestionActivity(sample)) when sample.active_hours >= 0
      && sample.active_hours <= 24
      && sample.p95_lateness_ns >= 0 ->
      if sample.p95_lateness_ns > 5 * minute_ns() do
        return Ok(Evidence.Hold(Availability.ExcessiveLateness))
      end
      case sample.last_record_ns do
        Some(last) when last >= horizon - day_ns() && last < horizon && sample.active_hours > 0 ->
          let required = 15 * minute_ns()
          if sample.active_hours >= 20 do
            Ok(silence(last, horizon, required))
          else if last >= horizon - required do
            Ok(Evidence.Recovery)
          else
            Ok(Evidence.Neutral)
          end
        None when sample.active_hours == 0 -> Ok(Evidence.Neutral)
        _ -> Err(WorkerError.InvalidObservation)
      end
    (MetricCondition.Quota(thresholds), MetricObservation.QuotaUsage(percent)) when finite(percent)
      && percent >= 0.0 ->
      let crossed = List.filter(thresholds, fn point -> percent >= Int.to_float(point) end)
      if crossed == [] do
        Ok(Evidence.Recovery)
      else
        Ok(Evidence.Breach(Some(List.last(crossed))))
      end
    (_, MetricObservation.NoRows) -> Ok(no_rows(rule.no_data))
    _ -> Err(WorkerError.InvalidObservation)
  end
end
