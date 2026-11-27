from AlertEvaluator import evaluate_event, evaluate_metric, initial_state, is_degraded, plan_metric
from AlertTypes import (
  Availability,
  Baseline,
  ChangeOffset,
  Commit,
  Comparison,
  Decision,
  Direction,
  DriftLevel,
  DriftObservation,
  Effect,
  EventObservation,
  EventPoint,
  EventRule,
  IngestionSample,
  InstanceState,
  MessageMode,
  MetricCondition,
  MetricObservation,
  MetricPlan,
  MetricRead,
  MetricRule,
  NoDataPolicy,
  Phase,
  Progress,
  TemplateObservation,
  Window,
  WorkerError
)

fn minutes(value :: Int) -> Int do
  value * 60_000_000_000
end

fn time(value :: Int) -> Int do
  minutes(30_000_000 + value)
end

fn rule(condition :: MetricCondition) -> MetricRule do
  MetricRule {
    condition: condition,
    window_ns: minutes(5),
    delay_ns: minutes(1),
    hold_ns: minutes(2),
    resolve_after_ns: minutes(2),
    no_data: NoDataPolicy.Keep
  }
end

fn read(plan :: MetricPlan) -> MetricRead do
  case plan do
    MetricPlan.ReadMetric(window) -> window
    _ -> panic("expected a metric read")
  end
end

fn held(plan :: MetricPlan) -> Commit do
  case plan do
    MetricPlan.HoldMetric(commit) -> commit
    _ -> panic("expected a delayed evaluation")
  end
end

fn assert_skipped(plan :: MetricPlan) do
  case plan do
    MetricPlan.SkipMetric -> ()
    _ -> panic("expected a skipped evaluation")
  end
end

fn assert_ignored(decision :: Decision) do
  case decision do
    Decision.NoChange -> ()
    _ -> panic("unexpected state write")
  end
end

fn changed(decision :: Decision,
  state :: InstanceState,
  effects :: List<Effect>) -> InstanceState do
  case decision do
    Decision.Apply(commit) ->
      assert_eq(commit.expected_attempt, state.last_attempt)
      assert(commit.effects == effects)
      case commit.progress do
        Progress.StatusOnly ->
          assert_eq(commit.next.evaluated_through, state.evaluated_through)
          assert_eq(commit.next.event_position, state.event_position)
        Progress.MetricThrough(horizon) ->
          assert_eq(commit.next.evaluated_through, Some(horizon))
          assert_eq(commit.next.event_position, None)
        Progress.EventThrough(point) ->
          assert_eq(commit.next.evaluated_through, Some(point.at_ns))
          assert_eq(commit.next.event_position, Some(point.position))
      end
      commit.next
    _ -> panic("expected a fenced state write")
  end
end

fn tick(config :: MetricRule, state :: InstanceState, minute :: Int) -> MetricRead do
  let now = time(minute) + config.delay_ns
  read(plan_metric(config, state, now, now, Some(now)))
end

fn sample(config :: MetricRule,
  state :: InstanceState,
  minute :: Int,
  input :: MetricObservation,
  phase :: Phase,
  effects :: List<Effect>) -> InstanceState do
  let planned = tick(config, state, minute)
  let next = changed(evaluate_metric(config, state, planned, Ok(input)), state, effects)
  assert(next.phase == phase)
  assert_eq(next.evaluated_through, Some(time(minute)))
  next
end

fn fault_and_overlap(config :: MetricRule, input :: MetricObservation) do
  let start = initial_state()
  let planned = tick(config, start, 0)
  let failed = changed(evaluate_metric(config, start, planned, Err(WorkerError.Timeout)), start, [])
  assert(failed.phase == start.phase)
  assert_eq(failed.evaluated_through, None)
  assert(failed.last_error == Some(WorkerError.Timeout))
  assert_eq(failed.consecutive_errors, 1)
  assert_ignored(evaluate_metric(config, failed, planned, Err(WorkerError.Timeout)))
  let newer_read = tick(config, start, 1)
  assert_ignored(evaluate_metric(config, failed, newer_read, Ok(input)))
  let replanned = tick(config, failed, 1)
  let next = changed(evaluate_metric(config, failed, replanned, Ok(input)), failed, [])
  assert(next.phase == Phase.Healthy)
  assert(next.last_error == None)
  assert_eq(next.consecutive_errors, 0)
  assert_eq(next.evaluated_through, Some(time(1)))
  assert_ignored(evaluate_metric(config, next, replanned, Ok(input)))
  assert_skipped(plan_metric(config, next, time(9), time(1) + config.delay_ns, Some(time(1))))
  assert_skipped(plan_metric(config, next, time(10), time(0) + config.delay_ns, Some(time(0))))
  case config.condition do
    MetricCondition.Quota(_) ->
      let independent = read(plan_metric(config, next, time(11), time(10), Some(time(4))))
      assert(independent.current.until_ns == time(10) - config.delay_ns)
    _ ->
      let delayed = held(plan_metric(config, next, time(11), time(10), Some(time(4))))
      assert(delayed.next.phase == next.phase)
      assert_eq(delayed.next.evaluated_through, next.evaluated_through)
      assert(delayed.next.availability == Availability.StaleWatermark)
      assert(delayed.progress == Progress.StatusOnly)
      assert(delayed.effects == [])
  end
end

test("select the earlier delayed cutoff and watermark, floor the minute and shift comparison windows") do
  let previous_day = rule(MetricCondition.Change(ChangeOffset.Day, Direction.Up, 20.0, 10.0))
  let start = initial_state()
  let plan = read(plan_metric(previous_day, start, 1, time(10) + 500, Some(time(8) + 500)))
  assert(plan.current == Window { from_ns: time(3), until_ns: time(8) })
  assert(plan.previous == Some(Window { from_ns: time(3 - 1440), until_ns: time(8 - 1440) }))
  let week = rule(MetricCondition.Change(ChangeOffset.Week, Direction.Up, 20.0, 10.0))
  let plan = read(plan_metric(week, start, 1, time(10) + 500, Some(time(10))))
  assert(plan.current == Window { from_ns: time(4), until_ns: time(9) })
  assert(plan.previous == Some(Window { from_ns: time(4 - 10080), until_ns: time(9 - 10080) }))
  let previous = rule(MetricCondition.Change(ChangeOffset.Window, Direction.Up, 20.0, 10.0))
  let plan = read(plan_metric(previous, start, 1, time(10), Some(time(5))))
  assert(plan.current.until_ns == time(5))
  assert(plan.previous == Some(Window { from_ns: time(-5), until_ns: time(0) }))
  let missing = held(plan_metric(previous, start, 1, time(10), None))
  assert(missing.next.availability == Availability.MissingWatermark)
  assert_eq(missing.next.evaluated_through, None)
  assert(missing.effects == [])
end

test("threshold advances all phases with a dead band, recovery debounce and an exact flap deadline") do
  let config = rule(MetricCondition.Threshold(Comparison.Greater, 800.0, 700.0))
  fault_and_overlap(config, MetricObservation.Scalar(600.0))
  let start = initial_state()
  let high = MetricObservation.Scalar(801.0)
  let middle = MetricObservation.Scalar(700.0)
  let low = MetricObservation.Scalar(699.0)
  let next = sample(config, start, 0, high, Phase.Pending(time(0)), [])
  let next = sample(config, next, 1, middle, Phase.Healthy, [])
  let next = sample(config, next, 2, high, Phase.Pending(time(2)), [])
  let next = sample(config,
    next,
    4,
    high,
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let next = sample(config, next, 5, low, Phase.Firing(Some(time(5)), None), [])
  let next = sample(config, next, 7, middle, Phase.Firing(None, None), [])
  let next = sample(config, next, 8, low, Phase.Firing(Some(time(8)), None), [])
  let next = sample(config,
    next,
    10,
    low,
    Phase.Resolved(time(10)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = sample(config,
    next,
    39,
    high,
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let next = sample(config, next, 40, low, Phase.Firing(Some(time(40)), None), [])
  let next = sample(config,
    next,
    42,
    low,
    Phase.Resolved(time(42)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = sample(config,
    next,
    72,
    high,
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let _ = sample(config, next, 73, high, Phase.Pending(time(73)), [Effect.Closed])
end

test("threshold comparators use complementary recovery when both thresholds are equal and zero holds fire immediately") do
  for (op, boundary_fires, firing, recovering) in [
    (Comparison.Greater, false, 11.0, 10.0),
    (Comparison.AtLeast, true, 10.0, 9.0),
    (Comparison.Less, false, 9.0, 10.0),
    (Comparison.AtMost, true, 10.0, 11.0)
  ] do
    let config = rule(MetricCondition.Threshold(op, 10.0, 10.0))
    let config = %{config | hold_ns: 0, resolve_after_ns: 0}
    let start = initial_state()
    let _ = if boundary_fires do
      sample(config,
        start,
        0,
        MetricObservation.Scalar(10.0),
        Phase.Firing(None, None),
        [Effect.Fired(MessageMode.Immediate, None)])
    else
      sample(config, start, 0, MetricObservation.Scalar(10.0), Phase.Healthy, [])
    end
    let next = sample(config,
      start,
      0,
      MetricObservation.Scalar(firing),
      Phase.Firing(None, None),
      [Effect.Fired(MessageMode.Immediate, None)])
    let _ = sample(config,
      next,
      1,
      MetricObservation.Scalar(recovering),
      Phase.Resolved(time(1)),
      [Effect.Recovered(MessageMode.Immediate)])
  end
end

test("change uses both strict floors, absolute prior and direction through pending, firing and recovery") do
  let config = rule(MetricCondition.Change(ChangeOffset.Window, Direction.Down, 20.0, 10.0))
  let wrong_way = MetricObservation.Compared(-60.0, -100.0)
  fault_and_overlap(config, wrong_way)
  let next = sample(config,
    initial_state(),
    0,
    MetricObservation.Compared(-120.0, -100.0),
    Phase.Healthy,
    [])
  let next = sample(config, next, 1, MetricObservation.Compared(-11.0, -1.0), Phase.Healthy, [])
  let next = sample(config,
    next,
    2,
    MetricObservation.Compared(-21.0, 0.0),
    Phase.Pending(time(2)),
    [])
  let lower = MetricObservation.Compared(-121.0, -100.0)
  let next = sample(config,
    next,
    4,
    lower,
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let next = sample(config, next, 5, wrong_way, Phase.Firing(Some(time(5)), None), [])
  let next = sample(config,
    next,
    8,
    wrong_way,
    Phase.Resolved(time(8)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = sample(config, next, 38, wrong_way, Phase.Healthy, [Effect.Closed])
end

fn baseline(days :: Int, value :: Float) -> MetricObservation do
  MetricObservation.WithBaseline(value,
    Baseline { history_ns: minutes(1440 * days), p25: 10.0, p50: 15.0, p75: 20.0 })
end

test("anomaly arms after 24h, uses the fallback then seasonal band and narrows the recovery band") do
  let config = rule(MetricCondition.Anomaly(Direction.Up, 3.0, 10.0))
  fault_and_overlap(config, baseline(7, 15.0))
  let next = sample(config,
    initial_state(),
    0,
    MetricObservation.AnomalyHistoryTooShort(minutes(1439)),
    Phase.Healthy,
    [])
  assert(next.availability == Availability.BaselineUnarmed)
  let next = sample(config, next, 1, baseline(1, 60.0), Phase.Healthy, [])
  assert(next.availability == Availability.Ready)
  let next = sample(config, next, 2, baseline(1, 61.0), Phase.Pending(time(2)), [])
  let next = sample(config,
    next,
    4,
    baseline(7, 51.0),
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let next = sample(config, next, 5, baseline(7, 41.0), Phase.Firing(None, None), [])
  let next = sample(config, next, 6, baseline(7, 40.0), Phase.Firing(Some(time(6)), None), [])
  let next = sample(config,
    next,
    8,
    baseline(7, 0.0),
    Phase.Resolved(time(8)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = sample(config, next, 38, baseline(7, -100.0), Phase.Healthy, [Effect.Closed])
  let floor = rule(MetricCondition.Anomaly(Direction.Either, 0.5, 40.0))
  let _ = sample(floor, initial_state(), 0, baseline(7, 55.0), Phase.Healthy, [])
end

fn seen(minute :: Int) -> MetricObservation do
  MetricObservation.AbsenceActivity(Some(time(minute)))
end

test("absence arms from recent activity, proves continuous silence and recovers only with evidence or policy") do
  let config = rule(MetricCondition.Absence(minutes(1440)))
  let config = %{config | hold_ns: minutes(5)}
  fault_and_overlap(config, seen(0))
  let next = sample(config,
    initial_state(),
    0,
    MetricObservation.AbsenceActivity(None),
    Phase.Healthy,
    [])
  let next = sample(config, next, 1, seen(0), Phase.Healthy, [])
  let next = sample(config, next, 2, seen(0), Phase.Pending(time(0)), [])
  let next = sample(config, next, 4, seen(3), Phase.Healthy, [])
  let next = sample(config, next, 8, seen(3), Phase.Pending(time(3)), [])
  let next = sample(config,
    next,
    9,
    seen(3),
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let next = sample(config,
    next,
    1444,
    MetricObservation.AbsenceActivity(None),
    Phase.Firing(None, None),
    [])
  let next = sample(config, next, 1445, seen(1444), Phase.Firing(Some(time(1445)), None), [])
  let next = sample(config,
    next,
    1447,
    seen(1446),
    Phase.Resolved(time(1447)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = sample(config, next, 1477, seen(1476), Phase.Healthy, [Effect.Closed])
  let immediate = %{config | hold_ns: 0}
  let _ = sample(immediate,
    initial_state(),
    6,
    seen(0),
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
end

fn ingestion(minute :: Int, hours :: Int, lateness :: Int) -> MetricObservation do
  MetricObservation.IngestionActivity(IngestionSample {
    last_record_ns: Some(time(minute)),
    active_hours: hours,
    p95_lateness_ns: lateness
  })
end

test("ingestion stops only after an eligible production service misses its whole 15-minute range") do
  let config = rule(MetricCondition.IngestionStopped)
  let config = %{config | window_ns: minutes(15), hold_ns: minutes(15)}
  fault_and_overlap(config, ingestion(0, 20, 0))
  let next = sample(config,
    initial_state(),
    15,
    ingestion(0, 20, minutes(5)),
    Phase.Pending(time(0)),
    [])
  let next = sample(config, next, 16, ingestion(0, 19, minutes(5)), Phase.Healthy, [])
  let next = sample(config, next, 17, ingestion(0, 20, minutes(5) + 1), Phase.Healthy, [])
  assert(next.availability == Availability.ExcessiveLateness)
  let next = sample(config,
    next,
    18,
    ingestion(0, 20, minutes(5)),
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let next = sample(config, next, 19, ingestion(18, 19, 0), Phase.Firing(Some(time(19)), None), [])
  let next = sample(config,
    next,
    21,
    ingestion(20, 19, 0),
    Phase.Resolved(time(21)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = sample(config, next, 51, ingestion(50, 20, 0), Phase.Healthy, [Effect.Closed])
end

test("quota is independent of the shard and escalates each higher configured threshold once per firing") do
  let config = rule(MetricCondition.Quota([80, 100]))
  fault_and_overlap(config, MetricObservation.QuotaUsage(79.0))
  let next = sample(config,
    initial_state(),
    0,
    MetricObservation.QuotaUsage(80.0),
    Phase.Pending(time(0)),
    [])
  let next = sample(config,
    next,
    2,
    MetricObservation.QuotaUsage(90.0),
    Phase.Firing(None, Some(80)),
    [Effect.Fired(MessageMode.Immediate, Some(80))])
  let next = sample(config,
    next,
    3,
    MetricObservation.QuotaUsage(100.0),
    Phase.Firing(None, Some(100)),
    [Effect.QuotaEscalated(MessageMode.Immediate, 100)])
  let next = sample(config,
    next,
    4,
    MetricObservation.QuotaUsage(90.0),
    Phase.Firing(None, Some(100)),
    [])
  let next = sample(config,
    next,
    5,
    MetricObservation.QuotaUsage(105.0),
    Phase.Firing(None, Some(100)),
    [])
  let next = sample(config,
    next,
    6,
    MetricObservation.QuotaUsage(79.0),
    Phase.Firing(Some(time(6)), Some(100)),
    [])
  let next = sample(config,
    next,
    8,
    MetricObservation.QuotaUsage(79.0),
    Phase.Resolved(time(8)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = sample(config,
    next,
    38,
    MetricObservation.QuotaUsage(79.0),
    Phase.Healthy,
    [Effect.Closed])
end

test("no-data policies, watermark stalls and three worker faults preserve incident state and fence unknown durations") do
  let config = rule(MetricCondition.Threshold(Comparison.Greater, 10.0, 8.0))
  let high = MetricObservation.Scalar(15.0)
  let next = sample(config, initial_state(), 0, high, Phase.Pending(time(0)), [])
  let next = sample(config, next, 1, MetricObservation.NoRows, Phase.Pending(time(0)), [])
  let next = sample(config, next, 3, high, Phase.Pending(time(3)), [])
  let delayed = held(plan_metric(config, next, time(20), time(20), Some(time(3))))
  assert(delayed.next.phase == next.phase)
  assert_eq(delayed.next.evaluated_through, next.evaluated_through)
  assert(delayed.effects == [])
  let next = sample(config, delayed.next, 21, high, Phase.Pending(time(21)), [])
  let next = sample(config,
    next,
    23,
    high,
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let recover = %{config | no_data: NoDataPolicy.Recover}
  let next = sample(recover,
    next,
    24,
    MetricObservation.NoRows,
    Phase.Firing(Some(time(24)), None),
    [])
  let failure = changed(evaluate_metric(recover,
      next,
      tick(recover, next, 25),
      Err(WorkerError.Timeout)),
    next,
    [])
  let second = changed(evaluate_metric(recover,
      failure,
      tick(recover, failure, 26),
      Err(WorkerError.ReadFailed)),
    failure,
    [])
  assert(!is_degraded(second))
  let invalid = MetricObservation.Compared(1.0, 2.0)
  let third = changed(evaluate_metric(recover, second, tick(recover, second, 27), Ok(invalid)),
    second,
    [])
  assert(third.phase == Phase.Firing(Some(time(24)), None))
  assert_eq(third.evaluated_through, Some(time(24)))
  assert_eq(third.consecutive_errors, 3)
  assert(is_degraded(third))
  assert(third.last_error == Some(WorkerError.InvalidObservation))
  let now = time(27) + recover.delay_ns
  assert_skipped(plan_metric(recover, third, now, now, Some(now)))
  let retry = read(plan_metric(recover, third, now + 1, now, Some(now)))
  let next = changed(evaluate_metric(recover, third, retry, Ok(MetricObservation.NoRows)),
    third,
    [])
  assert(next.phase == Phase.Firing(Some(time(27)), None))
  assert_eq(next.evaluated_through, Some(time(27)))
  assert_eq(next.consecutive_errors, 0)
  assert(!is_degraded(next))
  assert(next.last_error == None)
  let _ = sample(recover,
    next,
    29,
    MetricObservation.NoRows,
    Phase.Resolved(time(29)),
    [Effect.Recovered(MessageMode.Immediate)])
end

fn event(config :: EventRule,
  state :: InstanceState,
  position :: Int,
  minute :: Int,
  input :: EventObservation,
  phase :: Phase,
  effects :: List<Effect>) -> InstanceState do
  let point = EventPoint { position: position, at_ns: time(minute) }
  let next = changed(evaluate_event(config, state, position, point, Ok(input)), state, effects)
  assert(next.phase == phase)
  assert_eq(next.evaluated_through, Some(point.at_ns))
  assert_eq(next.event_position, Some(point.position))
  next
end

fn event_fault_and_overlap(config :: EventRule, input :: EventObservation) do
  let start = initial_state()
  let point = EventPoint { position: 1, at_ns: time(0) }
  let failure = changed(evaluate_event(config, start, 1, point, Err(WorkerError.ReadFailed)),
    start,
    [])
  assert_eq(failure.evaluated_through, None)
  assert_eq(failure.event_position, None)
  assert(failure.phase == Phase.Healthy)
  assert(failure.last_error == Some(WorkerError.ReadFailed))
  assert_ignored(evaluate_event(config, failure, 1, point, Err(WorkerError.ReadFailed)))
  let next = changed(evaluate_event(config, failure, 2, point, Ok(input)), failure, [])
  assert(next.phase == Phase.Healthy)
  assert_eq(next.evaluated_through, Some(time(0)))
  assert_eq(next.event_position, Some(1))
  assert(next.last_error == None)
  assert_ignored(evaluate_event(config, next, 3, point, Ok(input)))
  assert_ignored(evaluate_event(config,
    next,
    3,
    %{point | position: 2, at_ns: time(-1)},
    Ok(input)))
  let same_time = changed(evaluate_event(config, next, 3, %{point | position: 2}, Ok(input)),
    next,
    [])
  assert_eq(same_time.evaluated_through, Some(time(0)))
  assert_eq(same_time.event_position, Some(2))
end

fn template_signal(env :: String, first_errors :: Int) -> EventObservation do
  EventObservation.TemplateEvent(TemplateObservation.NewTemplate(env, first_errors))
end

test("new error templates fire from a matching registry signal and clear by acknowledgement or 24h quiet") do
  let config = EventRule.NewErrorTemplate("production", 5)
  event_fault_and_overlap(config, template_signal("production", 4))
  let next = event(config, initial_state(), 1, 0, template_signal("staging", 6), Phase.Healthy, [])
  let next = event(config,
    next,
    2,
    1,
    template_signal("production", 5),
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let duplicate = EventPoint { position: 2, at_ns: time(1) }
  assert_ignored(evaluate_event(config, next, 3, duplicate, Ok(template_signal("production", 5))))
  let next = event(config,
    next,
    3,
    2,
    EventObservation.TemplateEvent(TemplateObservation.TemplateAcknowledged),
    Phase.Resolved(time(2)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = event(config,
    next,
    4,
    3,
    template_signal("production", 5),
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let quiet = EventObservation.TemplateEvent(TemplateObservation.TemplateQuietSince(time(3)))
  let next = event(config, next, 5, 1442, quiet, Phase.Firing(None, None), [])
  let next = event(config,
    next,
    6,
    1443,
    EventObservation.AdvanceEventTime,
    Phase.Firing(None, None),
    [])
  let next = event(config,
    next,
    7,
    1443,
    quiet,
    Phase.Resolved(time(1443)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = event(config,
    next,
    8,
    1474,
    EventObservation.AdvanceEventTime,
    Phase.Healthy,
    [Effect.Closed])
end

fn finding(level :: DriftLevel) -> EventObservation do
  EventObservation.DriftEvent(DriftObservation.Finding(level))
end

test("drift fires at the configured level and clears on newer reports, PR closure or authorized acknowledgement") do
  let config = EventRule.Drift(DriftLevel.Warning)
  event_fault_and_overlap(config, finding(DriftLevel.Info))
  let next = event(config,
    initial_state(),
    1,
    0,
    finding(DriftLevel.Warning),
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let wrong_type = EventObservation.TemplateEvent(TemplateObservation.TemplateAcknowledged)
  let failure = changed(evaluate_event(config,
      next,
      2,
      EventPoint { position: 2, at_ns: time(1) },
      Ok(wrong_type)),
    next,
    [])
  assert(failure.last_error == Some(WorkerError.InvalidObservation))
  assert(failure.phase == Phase.Firing(None, None))
  assert_eq(failure.event_position, Some(1))
  let persistent = EventObservation.DriftEvent(DriftObservation.NewerReport(Some(DriftLevel.Warning)))
  let next = event(config, failure, 3, 1, persistent, Phase.Firing(None, None), [])
  let below = EventObservation.DriftEvent(DriftObservation.NewerReport(Some(DriftLevel.Info)))
  let next = event(config,
    next,
    4,
    2,
    below,
    Phase.Resolved(time(2)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = event(config,
    next,
    5,
    3,
    finding(DriftLevel.Breaking),
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let closed = EventObservation.DriftEvent(DriftObservation.PullRequestClosed)
  let next = event(config,
    next,
    6,
    4,
    closed,
    Phase.Resolved(time(4)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = event(config,
    next,
    7,
    5,
    finding(DriftLevel.Warning),
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let ack = EventObservation.DriftEvent(DriftObservation.DriftAcknowledged)
  let next = event(config,
    next,
    8,
    6,
    ack,
    Phase.Resolved(time(6)),
    [Effect.Recovered(MessageMode.Immediate)])
  let _ = event(config,
    next,
    9,
    37,
    EventObservation.AdvanceEventTime,
    Phase.Healthy,
    [Effect.Closed])
end

test("the third recent reopen selects digest mode and six data-time healthy hours clear it") do
  let condition = MetricCondition.Threshold(Comparison.Greater, 10.0, 9.0)
  let config = %{rule(condition) | hold_ns: 0, resolve_after_ns: 0}
  let high = MetricObservation.Scalar(11.0)
  let low = MetricObservation.Scalar(8.0)
  let next = sample(config,
    initial_state(),
    0,
    high,
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
  let next = sample(config,
    next,
    1,
    low,
    Phase.Resolved(time(1)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = sample(config,
    next,
    2,
    high,
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let next = sample(config,
    next,
    3,
    low,
    Phase.Resolved(time(3)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = sample(config,
    next,
    4,
    high,
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let next = sample(config,
    next,
    1420,
    low,
    Phase.Resolved(time(1420)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = sample(config,
    next,
    1443,
    high,
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  assert_eq(next.recent_reopens, [time(1443), time(4)])
  let next = sample(config,
    next,
    1444,
    low,
    Phase.Resolved(time(1444)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = sample(config,
    next,
    1445,
    high,
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.Immediate, None)])
  let next = sample(config,
    next,
    1446,
    low,
    Phase.Resolved(time(1446)),
    [Effect.Recovered(MessageMode.Immediate)])
  let next = sample(config,
    next,
    1447,
    high,
    Phase.Firing(None, None),
    [Effect.Reopened(MessageMode.HourlyDigest, None)])
  assert(next.flapping)
  assert_eq(next.recent_reopens, [time(1447), time(1445), time(1443)])
  let next = sample(config,
    next,
    1448,
    low,
    Phase.Resolved(time(1448)),
    [Effect.Recovered(MessageMode.HourlyDigest)])
  let next = sample(config, next, 1479, low, Phase.Healthy, [Effect.Closed])
  let next = sample(config, next, 1838, low, Phase.Healthy, [])
  assert(next.flapping)
  let next = sample(config, next, 1839, low, Phase.Healthy, [])
  assert(!next.flapping)
  let _ = sample(config,
    next,
    1840,
    high,
    Phase.Firing(None, None),
    [Effect.Fired(MessageMode.Immediate, None)])
end

test("competing reads of one horizon propose the same effect against a single committed snapshot") do
  let condition = MetricCondition.Threshold(Comparison.Greater, 10.0, 10.0)
  let config = %{rule(condition) | hold_ns: 0}
  let start = initial_state()
  let now = time(1) + config.delay_ns
  let first = read(plan_metric(config, start, 1, now, Some(now)))
  let competing = read(plan_metric(config, start, 2, now, Some(now)))
  let high = Ok(MetricObservation.Scalar(12.0))
  let effects = [Effect.Fired(MessageMode.Immediate, None)]
  let winner = changed(evaluate_metric(config, start, first, high), start, effects)
  let uncommitted = changed(evaluate_metric(config, start, competing, high), start, effects)
  assert_eq(uncommitted.evaluated_through, winner.evaluated_through)
  assert_ignored(evaluate_metric(config, winner, competing, high))
  assert_ignored(evaluate_metric(config, winner, competing, Err(WorkerError.Timeout)))
  assert_skipped(plan_metric(config, winner, 3, now, Some(now)))
end
