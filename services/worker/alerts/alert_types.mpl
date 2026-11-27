pub type Comparison do
  Greater
  AtLeast
  Less
  AtMost
end deriving(Eq)

pub type Direction do
  Up
  Down
  Either
end

pub type ChangeOffset do
  Window
  Day
  Week
end

pub type MetricCondition do
  Threshold(Comparison, Float, Float)
  Change(ChangeOffset, Direction, Float, Float)
  Anomaly(Direction, Float, Float)
  Absence(Int)
  IngestionStopped
  Quota(List<Int>)
end

pub type NoDataPolicy do
  Keep
  Recover
end

pub struct MetricRule do
  condition :: MetricCondition
  window_ns :: Int
  delay_ns :: Int
  hold_ns :: Int
  resolve_after_ns :: Int
  no_data :: NoDataPolicy
end

pub struct Window do
  from_ns :: Int
  until_ns :: Int
end deriving(Eq)

pub struct MetricRead do
  expected_attempt :: Option<Int>
  attempt :: Int
  current :: Window
  previous :: Option<Window>
end

pub struct Baseline do
  history_ns :: Int
  p25 :: Float
  p50 :: Float
  p75 :: Float
end

pub struct IngestionSample do
  last_record_ns :: Option<Int>
  active_hours :: Int
  p95_lateness_ns :: Int
end

pub type MetricObservation do
  Scalar(Float)
  Compared(Float, Float)
  WithBaseline(Float, Baseline)
  AnomalyHistoryTooShort(Int)
  AbsenceActivity(Option<Int>)
  IngestionActivity(IngestionSample)
  QuotaUsage(Float)
  NoRows
end

pub type DriftLevel do
  Info
  Warning
  Breaking
end

pub type EventRule do
  NewErrorTemplate(String, Int)
  Drift(DriftLevel)
end

pub struct EventPoint do
  position :: Int
  at_ns :: Int
end deriving(Eq)

pub type TemplateObservation do
  NewTemplate(String, Int)
  TemplateAcknowledged
  TemplateQuietSince(Int)
end

pub type DriftObservation do
  Finding(DriftLevel)
  PullRequestClosed
  NewerReport(Option<DriftLevel>)
  DriftAcknowledged
end

pub type EventObservation do
  TemplateEvent(TemplateObservation)
  DriftEvent(DriftObservation)
  AdvanceEventTime
end

pub type WorkerError do
  Timeout
  ReadFailed
  InvalidObservation
end deriving(Eq)

pub type Availability do
  Ready
  MissingWatermark
  StaleWatermark
  BaselineUnarmed
  ExcessiveLateness
end deriving(Eq)

pub type Phase do
  Healthy
  Pending(Int)
  Firing(Option<Int>, Option<Int>)
  Resolved(Int)
end deriving(Eq)

pub struct InstanceState do
  phase :: Phase
  evaluated_through :: Option<Int>
  event_position :: Option<Int>
  last_attempt :: Option<Int>
  availability :: Availability
  last_error :: Option<WorkerError>
  consecutive_errors :: Int
  continuity_lost :: Bool
  recent_reopens :: List<Int>
  flapping :: Bool
  ok_since :: Option<Int>
end deriving(Eq)

pub type MessageMode do
  Immediate
  HourlyDigest
end deriving(Eq)

pub type Effect do
  Fired(MessageMode, Option<Int>)
  Reopened(MessageMode, Option<Int>)
  Recovered(MessageMode)
  Closed
  QuotaEscalated(MessageMode, Int)
end deriving(Eq)

pub type Progress do
  StatusOnly
  MetricThrough(Int)
  EventThrough(EventPoint)
end deriving(Eq)

pub struct Commit do
  expected_attempt :: Option<Int>
  progress :: Progress
  next :: InstanceState
  effects :: List<Effect>
end

pub type Decision do
  NoChange
  Apply(Commit)
end

pub type MetricPlan do
  SkipMetric
  HoldMetric(Commit)
  ReadMetric(MetricRead)
end
