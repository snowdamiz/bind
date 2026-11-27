from AlertEvaluator import initial_state
from AlertTypes import Availability, InstanceState, Phase, WorkerError

struct MetricSnapshot do
  format :: Int
  phase :: String
  phase_since :: Option<Int>
  quota_level :: Option<Int>
  availability :: String
  last_error :: Option<String>
  consecutive_errors :: Int
  continuity_lost :: Bool
  recent_reopens :: List<Int>
  flapping :: Bool
  ok_since :: Option<Int>
end deriving(Json)

fn encode_availability(value :: Availability) -> String do
  case value do
    Ready -> "ready"
    MissingWatermark -> "missing_watermark"
    StaleWatermark -> "stale_watermark"
    BaselineUnarmed -> "baseline_unarmed"
    ExcessiveLateness -> "excessive_lateness"
  end
end

fn encode_error(value :: WorkerError) -> String do
  case value do
    Timeout -> "timeout"
    ReadFailed -> "read_failed"
    InvalidObservation -> "invalid_observation"
  end
end

pub fn encode_metric_snapshot(state :: InstanceState) -> String do
  let (phase, since, level) = case state.phase do
    Healthy -> ("ok", None, None)
    Pending(at) -> ("pending", Some(at), None)
    Firing(since, level) -> ("firing", since, level)
    Resolved(at) -> ("resolved", Some(at), None)
  end
  Json.encode(MetricSnapshot.to_json(MetricSnapshot {
    format: 1,
    phase: phase,
    phase_since: since,
    quota_level: level,
    availability: encode_availability(state.availability),
    last_error: Option.map(state.last_error, encode_error),
    consecutive_errors: state.consecutive_errors,
    continuity_lost: state.continuity_lost,
    recent_reopens: state.recent_reopens,
    flapping: state.flapping,
    ok_since: state.ok_since
  }))
end

pub fn decode_metric_snapshot(text :: String,
  attempt :: Option<Int>,
  horizon :: Option<Int>) -> InstanceState!String do
  if attempt == None && horizon == None && text == "" do
    return Ok(initial_state())
  end
  if attempt == None do
    return Err("missing persisted alert attempt")
  end
  let snapshot = MetricSnapshot.from_json(text)?
  if snapshot.format != 1 do
    return Err("unsupported alert instance format")
  end
  let phase = case (snapshot.phase, snapshot.phase_since, snapshot.quota_level) do
    ("ok", None, None) -> Phase.Healthy
    ("pending", Some(at), None) -> Phase.Pending(at)
    ("firing", since, level) -> Phase.Firing(since, level)
    ("resolved", Some(at), None) -> Phase.Resolved(at)
    _ -> return Err("invalid persisted alert phase")
  end
  let availability = case snapshot.availability do
    "ready" -> Availability.Ready
    "missing_watermark" -> Availability.MissingWatermark
    "stale_watermark" -> Availability.StaleWatermark
    "baseline_unarmed" -> Availability.BaselineUnarmed
    "excessive_lateness" -> Availability.ExcessiveLateness
    _ -> return Err("invalid persisted alert availability")
  end
  let error = case snapshot.last_error do
    None -> None
    Some("timeout") -> Some(WorkerError.Timeout)
    Some("read_failed") -> Some(WorkerError.ReadFailed)
    Some("invalid_observation") -> Some(WorkerError.InvalidObservation)
    _ -> return Err("invalid persisted alert error")
  end
  Ok(InstanceState {
    phase: phase,
    evaluated_through: horizon,
    event_position: None,
    last_attempt: attempt,
    availability: availability,
    last_error: error,
    consecutive_errors: snapshot.consecutive_errors,
    continuity_lost: snapshot.continuity_lost,
    recent_reopens: snapshot.recent_reopens,
    flapping: snapshot.flapping,
    ok_since: snapshot.ok_since
  })
end
