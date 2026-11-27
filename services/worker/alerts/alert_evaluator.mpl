from AlertMetrics import Evidence, day_ns, metric_evidence, minute_ns
from AlertTypes import (
  Availability,
  ChangeOffset,
  Commit,
  Decision,
  DriftLevel,
  DriftObservation,
  Effect,
  EventObservation,
  EventPoint,
  EventRule,
  InstanceState,
  MessageMode,
  MetricCondition,
  MetricObservation,
  MetricPlan,
  MetricRead,
  MetricRule,
  Phase,
  Progress,
  TemplateObservation,
  Window,
  WorkerError
)

pub fn initial_state() -> InstanceState do
  InstanceState {
    phase: Phase.Healthy,
    evaluated_through: None,
    event_position: None,
    last_attempt: None,
    availability: Availability.Ready,
    last_error: None,
    consecutive_errors: 0,
    continuity_lost: false,
    recent_reopens: [],
    flapping: false,
    ok_since: None
  }
end

pub fn is_degraded(state :: InstanceState) -> Bool do
  state.consecutive_errors >= 3
end

fn newer(value :: Int, fence :: Option<Int>) -> Bool do
  case fence do
    None -> true
    Some(last) -> value > last
  end
end

fn propose(state :: InstanceState,
  attempt :: Int,
  progress :: Progress,
  next :: InstanceState,
  effects :: List<Effect>) -> Commit do
  Commit {
    expected_attempt: state.last_attempt,
    progress: progress,
    next: %{next | last_attempt: Some(attempt)},
    effects: effects
  }
end

fn prior_window(condition :: MetricCondition, window :: Window) -> Option<Window> do
  case condition do
    MetricCondition.Change(offset, _, _, _) ->
      let span = case offset do
        ChangeOffset.Window -> window.until_ns - window.from_ns
        ChangeOffset.Day -> day_ns()
        ChangeOffset.Week -> 7 * day_ns()
      end
      Some(Window { from_ns: window.from_ns - span, until_ns: window.until_ns - span })
    _ -> None
  end
end

pub fn plan_metric(rule :: MetricRule,
  state :: InstanceState,
  attempt :: Int,
  now_ns :: Int,
  watermark_ns :: Option<Int>) -> MetricPlan do
  if !newer(attempt, state.last_attempt) do
    return MetricPlan.SkipMetric
  end
  let cutoff = now_ns - rule.delay_ns
  let limit = case rule.condition do
    MetricCondition.Quota(_) -> cutoff
    _ ->
      case watermark_ns do
        Some(watermark) when watermark >= now_ns - 5 * minute_ns() ->
          if cutoff < watermark do
            cutoff
          else
            watermark
          end
        _ ->
          let reason = case watermark_ns do
            Some(_) -> Availability.StaleWatermark
            None -> Availability.MissingWatermark
          end
          let next = %{state | availability: reason, continuity_lost: true}
          return MetricPlan.HoldMetric(propose(state, attempt, Progress.StatusOnly, next, []))
      end
  end
  let remainder = limit % minute_ns()
  let horizon = if remainder < 0 do
    limit - remainder - minute_ns()
  else
    limit - remainder
  end
  if !newer(horizon, state.evaluated_through) do
    return MetricPlan.SkipMetric
  end
  let window = Window { from_ns: horizon - rule.window_ns, until_ns: horizon }
  MetricPlan.ReadMetric(MetricRead {
    expected_attempt: state.last_attempt,
    attempt: attempt,
    current: window,
    previous: prior_window(rule.condition, window)
  })
end

fn message_mode(flapping :: Bool) -> MessageMode do
  if flapping do
    MessageMode.HourlyDigest
  else
    MessageMode.Immediate
  end
end

fn fire(state :: InstanceState, level :: Option<Int>) -> (InstanceState, List<Effect>) do
  (%{state | phase: Phase.Firing(None, level)}, [Effect.Fired(message_mode(state.flapping), level)])
end

fn begin(state :: InstanceState,
  evidence :: Evidence,
  at :: Int,
  hold_ns :: Int) -> (InstanceState, List<Effect>) do
  case evidence do
    Evidence.Breach(level) ->
      if hold_ns == 0 do
        fire(state, level)
      else
        (%{state | phase: Phase.Pending(at)}, [])
      end
    Evidence.QuietSince(last, span) ->
      if last < at - span do
        fire(state, None)
      else
        (%{state | phase: Phase.Pending(last)}, [])
      end
    _ -> (state, [])
  end
end

fn pending(state :: InstanceState,
  evidence :: Evidence,
  at :: Int,
  hold_ns :: Int,
  since :: Int) -> (InstanceState, List<Effect>) do
  case evidence do
    Evidence.Breach(level) ->
      let start = if state.continuity_lost do
        at
      else
        since
      end
      if at - start >= hold_ns do
        fire(state, level)
      else
        (%{state | phase: Phase.Pending(start)}, [])
      end
    Evidence.QuietSince(_, _) -> begin(state, evidence, at, hold_ns)
    _ -> (%{state | phase: Phase.Healthy}, [])
  end
end

fn firing(state :: InstanceState,
  evidence :: Evidence,
  at :: Int,
  resolve_ns :: Int,
  recovery_since :: Option<Int>,
  quota_level :: Option<Int>) -> (InstanceState, List<Effect>) do
  let evidence = case evidence do
    Evidence.QuietSince(last, span) ->
      if last < at - span do
        Evidence.Neutral
      else
        Evidence.Recovery
      end
    _ -> evidence
  end
  case evidence do
    Evidence.Recovery ->
      let start = if state.continuity_lost do
        at
      else
        Option.unwrap_or(recovery_since, at)
      end
      if at - start >= resolve_ns do
        (%{state | phase: Phase.Resolved(at)}, [Effect.Recovered(message_mode(state.flapping))])
      else
        (%{state | phase: Phase.Firing(Some(start), quota_level)}, [])
      end
    Evidence.Breach(Some(level)) when newer(level, quota_level) ->
      (%{state | phase: Phase.Firing(None, Some(level))},
        [Effect.QuotaEscalated(message_mode(state.flapping), level)])
    _ -> (%{state | phase: Phase.Firing(None, quota_level)}, [])
  end
end

fn reopen(state :: InstanceState,
  at :: Int,
  level :: Option<Int>) -> (InstanceState, List<Effect>) do
  let recent = List.filter(state.recent_reopens, fn previous -> at - previous <= day_ns() end)
  let counted = List.take([at] ++ recent, 3)
  let flapping = state.flapping || List.length(counted) == 3
  let next = %{state |
    phase: Phase.Firing(None, level),
    recent_reopens: counted,
    flapping: flapping
  }
  (next, [Effect.Reopened(message_mode(flapping), level)])
end

fn resolved(state :: InstanceState,
  evidence :: Evidence,
  at :: Int,
  hold_ns :: Int,
  since :: Int) -> (InstanceState, List<Effect>) do
  if at - since >= 30 * minute_ns() do
    let (next, effects) = begin(%{state | phase: Phase.Healthy}, evidence, at, hold_ns)
    return (next, [Effect.Closed] ++ effects)
  end
  case evidence do
    Evidence.Breach(level) -> reopen(state, at, level)
    Evidence.QuietSince(last, span) when last < at - span -> reopen(state, at, None)
    _ -> (state, [])
  end
end

fn transition(state :: InstanceState,
  evidence :: Evidence,
  at :: Int,
  hold_ns :: Int,
  resolve_ns :: Int) -> (InstanceState, List<Effect>) do
  case evidence do
    Evidence.Hold(reason) -> return (%{state | availability: reason, continuity_lost: true}, [])
    _ -> ()
  end
  let (next, effects) = case state.phase do
    Phase.Healthy -> begin(state, evidence, at, hold_ns)
    Phase.Pending(since) -> pending(state, evidence, at, hold_ns, since)
    Phase.Firing(recovery_since, quota_level) -> firing(state,
      evidence,
      at,
      resolve_ns,
      recovery_since,
      quota_level)
    Phase.Resolved(since) -> resolved(state, evidence, at, hold_ns, since)
  end
  let ok_since = case next.phase do
    Phase.Healthy ->
      if state.continuity_lost do
        Some(at)
      else
        Some(Option.unwrap_or(state.ok_since, at))
      end
    _ -> None
  end
  let flapping = case ok_since do
    Some(since) when at - since >= 6 * 60 * minute_ns() -> false
    _ -> next.flapping
  end
  (%{next |
      availability: Availability.Ready,
      continuity_lost: false,
      ok_since: ok_since,
      flapping: flapping
    },
    effects)
end

fn applied(state :: InstanceState,
  attempt :: Int,
  at :: Int,
  event_position :: Option<Int>,
  result :: Result<Evidence, WorkerError>,
  hold_ns :: Int,
  resolve_ns :: Int) -> Decision do
  case result do
    Err(error) ->
      let errors = if state.consecutive_errors < 3 do
        state.consecutive_errors + 1
      else
        3
      end
      let next = %{state |
        last_error: Some(error),
        consecutive_errors: errors,
        continuity_lost: true
      }
      Decision.Apply(propose(state, attempt, Progress.StatusOnly, next, []))
    Ok(evidence) ->
      let progress = case event_position do
        Some(position) -> Progress.EventThrough(EventPoint { position: position, at_ns: at })
        None -> Progress.MetricThrough(at)
      end
      let (next, effects) = transition(state, evidence, at, hold_ns, resolve_ns)
      let next = %{next |
        evaluated_through: Some(at),
        event_position: event_position,
        last_error: None,
        consecutive_errors: 0
      }
      Decision.Apply(propose(state, attempt, progress, next, effects))
  end
end

pub fn evaluate_metric(rule :: MetricRule,
  state :: InstanceState,
  read :: MetricRead,
  observation :: Result<MetricObservation, WorkerError>) -> Decision do
  let horizon = read.current.until_ns
  if read.expected_attempt != state.last_attempt
    || !newer(read.attempt, state.last_attempt)
    || !newer(horizon, state.evaluated_through) do
    return Decision.NoChange
  end
  let evidence = Result.and_then(observation, fn value -> metric_evidence(rule, horizon, value) end)
  applied(state, read.attempt, horizon, None, evidence, rule.hold_ns, rule.resolve_after_ns)
end

fn drift_rank(level :: DriftLevel) -> Int do
  case level do
    DriftLevel.Info -> 0
    DriftLevel.Warning -> 1
    DriftLevel.Breaking -> 2
  end
end

fn event_evidence(rule :: EventRule,
  at :: Int,
  observation :: EventObservation) -> Result<Evidence, WorkerError> do
  case (rule, observation) do
    (_, EventObservation.AdvanceEventTime) -> Ok(Evidence.Neutral)
    (EventRule.NewErrorTemplate(env, minimum), EventObservation.TemplateEvent(template)) ->
      case template do
        TemplateObservation.NewTemplate(observed_env, qualifying_first_count) ->
          if observed_env == env && qualifying_first_count >= minimum do
            Ok(Evidence.Breach(None))
          else
            Ok(Evidence.Neutral)
          end
        TemplateObservation.TemplateAcknowledged -> Ok(Evidence.Recovery)
        TemplateObservation.TemplateQuietSince(since) ->
          if since > at do
            return Err(WorkerError.InvalidObservation)
          end
          if since <= at - day_ns() do
            Ok(Evidence.Recovery)
          else
            Ok(Evidence.Neutral)
          end
      end
    (EventRule.Drift(minimum), EventObservation.DriftEvent(drift)) ->
      case drift do
        DriftObservation.Finding(level) ->
          if drift_rank(level) >= drift_rank(minimum) do
            Ok(Evidence.Breach(None))
          else
            Ok(Evidence.Neutral)
          end
        DriftObservation.NewerReport(level) ->
          case level do
            Some(highest) when drift_rank(highest) >= drift_rank(minimum) -> Ok(Evidence.Neutral)
            _ -> Ok(Evidence.Recovery)
          end
        DriftObservation.PullRequestClosed -> Ok(Evidence.Recovery)
        DriftObservation.DriftAcknowledged -> Ok(Evidence.Recovery)
      end
    _ -> Err(WorkerError.InvalidObservation)
  end
end

pub fn evaluate_event(rule :: EventRule,
  state :: InstanceState,
  attempt :: Int,
  point :: EventPoint,
  observation :: Result<EventObservation, WorkerError>) -> Decision do
  if !newer(attempt, state.last_attempt)
    || !newer(point.position, state.event_position)
    || point.at_ns < Option.unwrap_or(state.evaluated_through, point.at_ns) do
    return Decision.NoChange
  end
  let evidence = Result.and_then(observation,
    fn value -> event_evidence(rule, point.at_ns, value) end)
  applied(state, attempt, point.at_ns, Some(point.position), evidence, 0, 0)
end
