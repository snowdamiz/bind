pub struct ProjectLimits do
  bytes_per_second :: Int
  burst_bytes :: Int
  daily_bytes :: Int
end

pub struct QuotaConfig do
  projects :: Map<Int, ProjectLimits>
  reply_timeout_ms :: Int
end

pub struct UsageSnapshot do
  # Whole UTC days since the Unix epoch.
  utc_day :: Int
  bytes_by_project :: Map<Int, Int>
end

pub struct QuotaTime do
  unix_ms :: Int
  monotonic_ns :: Int
end

pub type QuotaDecision do
  Admitted
  RateLimited(retry_after_seconds :: Int)
  DailyQuotaExceeded(retry_after_seconds :: Int)
end deriving(Eq, Debug)

pub type QuotaError do
  InvalidByteCount
  UnknownProject
  QuotaUnavailable
end deriving(Eq, Debug)

# Admission reserves the caller's byte count against both limits.
pub interface IngestQuota do
  fn admit(self, project_id :: Int, bytes :: Int) -> QuotaDecision!QuotaError
end

pub struct ActorIngestQuota do
  projects :: Map<Int, Pid>
  reply_timeout_ms :: Int
end

struct ProjectState do
  # One byte of credit is represented by 10^9 units to retain fractional refill.
  credit :: Int
  monotonic_ns :: Int
  utc_day :: Int
  used_bytes :: Int
end

struct ProjectPolicy do
  limits :: ProjectLimits
  clock :: Fun() -> QuotaTime
  timeout_ns :: Int
end

service ProjectQuota do
  fn init(policy :: ProjectPolicy, state :: ProjectState) -> (ProjectPolicy, ProjectState) do
    (policy, state)
  end

  call Admit(bytes :: Int, started_ns :: Int) :: QuotaDecision!QuotaError do |current|
    let (policy, state) = current
    if expired(started_ns, policy.timeout_ns) do
      (current, Err(QuotaUnavailable))
    else
      let now = policy.clock()
      if expired(started_ns, policy.timeout_ns) || !valid_time(now) do
        (current, Err(QuotaUnavailable))
      else
        let (next, decision) = assess(policy.limits, state, now, bytes)
        ((policy, next), Ok(decision))
      end
    end
  end
end

fn nanos_per_second() -> Int = 1_000_000_000

fn millis_per_day() -> Int = 86_400_000

fn max_int() -> Int = 9_223_372_036_854_775_807

pub fn utc_day(unix_ms :: Int) -> Int = unix_ms / millis_per_day()

pub fn start_ingest_quota(config :: QuotaConfig,
  snapshot :: Option<UsageSnapshot>) -> ActorIngestQuota!String do
  start_ingest_quota_with_clock(config,
    snapshot,
    fn() do
      QuotaTime {
        unix_ms: DateTime.to_unix_ms(DateTime.utc_now()),
        monotonic_ns: Monotonic.now_nanos()
      }
    end)
end

# The configured projects are the node's quota actors for the lifetime of the instance.
# The startup snapshot supplies cumulative bytes for the current UTC day.
# A missing usage entry starts at zero. An older snapshot is ignored.
pub fn start_ingest_quota_with_clock(config :: QuotaConfig,
  snapshot :: Option<UsageSnapshot>,
  clock :: Fun() -> QuotaTime) -> ActorIngestQuota!String do
  if config.reply_timeout_ms <= 0 || config.reply_timeout_ms > max_int() / 1_000_000 do
    return Err("invalid quota reply timeout")
  end
  let now = clock()
  if !valid_time(now) do
    return Err("invalid quota clock")
  end
  let day = utc_day(now.unix_ms)
  let usage = case snapshot do
    None -> Map.new()
    Some(loaded) ->
      if loaded.utc_day < 0 || loaded.utc_day > day do
        return Err("invalid usage snapshot day")
      end
      if loaded.utc_day == day do
        loaded.bytes_by_project
      else
        Map.new()
      end
  end
  for {id, limits} in config.projects do
    if limits.bytes_per_second <= 0
      || limits.burst_bytes <= 0
      || limits.burst_bytes > max_int() / nanos_per_second()
      || limits.daily_bytes < 0 do
      return Err("invalid quota limits for project #{id}")
    end
    if Map.has_key(usage, id) && Map.get(usage, id) < 0 do
      return Err("negative usage for project #{id}")
    end
  end
  let actors = for {id, limits} in config.projects do
    let used = if Map.has_key(usage, id) do
      Map.get(usage, id)
    else
      0
    end
    let state = ProjectState {
      credit: limits.burst_bytes * nanos_per_second(),
      monotonic_ns: now.monotonic_ns,
      utc_day: day,
      used_bytes: used
    }
    let policy = ProjectPolicy {
      limits: limits,
      clock: clock,
      timeout_ns: config.reply_timeout_ms * 1_000_000
    }
    (id, ProjectQuota.start(policy, state))
  end
  Ok(ActorIngestQuota {
    projects: Map.from_list(actors),
    reply_timeout_ms: config.reply_timeout_ms
  })
end

impl IngestQuota for ActorIngestQuota do
  fn admit(self, project_id :: Int, bytes :: Int) -> QuotaDecision!QuotaError do
    if bytes < 0 do
      return Err(InvalidByteCount)
    end
    if !Map.has_key(self.projects, project_id) do
      return Err(UnknownProject)
    end
    let project = Map.get(self.projects, project_id)
    let started_ns = Monotonic.now_nanos()
    let timeout_ms = self.reply_timeout_ms
    # The job contains a Mesh service panic if the project's bounded mailbox is full.
    let reply = Job.async(fn -> ProjectQuota.admit(project, bytes, started_ns) end)
    case Job.await_timeout(reply, timeout_ms) do
      Ok(result) -> result
      Err(_) -> Err(QuotaUnavailable)
    end
  end
end

fn expired(started_ns :: Int, timeout_ns :: Int) -> Bool do
  Monotonic.now_nanos() - started_ns >= timeout_ns
end

fn valid_time(now :: QuotaTime) -> Bool do
  now.monotonic_ns >= 0 && now.unix_ms >= 0 && now.unix_ms <= max_int() - millis_per_day()
end

fn max_value(a :: Int, b :: Int) -> Int do
  if a >= b do
    a
  else
    b
  end
end

fn round_up(value :: Int, unit :: Int) -> Int do
  if value == 0 do
    0
  else
    1 + (value - 1) / unit
  end
end

fn assess(limits :: ProjectLimits,
  state :: ProjectState,
  now :: QuotaTime,
  bytes :: Int) -> (ProjectState, QuotaDecision) do
  let capacity = limits.burst_bytes * nanos_per_second()
  let monotonic_ns = max_value(state.monotonic_ns, now.monotonic_ns)
  let elapsed = monotonic_ns - state.monotonic_ns
  let to_full_ns = round_up(capacity - state.credit, limits.bytes_per_second)
  let credit = if elapsed >= to_full_ns do
    capacity
  else
    state.credit + elapsed * limits.bytes_per_second
  end
  let day = max_value(state.utc_day, utc_day(now.unix_ms))
  let used = if day == state.utc_day do
    state.used_bytes
  else
    0
  end
  let current = ProjectState {
    credit: credit,
    monotonic_ns: monotonic_ns,
    utc_day: day,
    used_bytes: used
  }
  # A request larger than the burst can only retry as a smaller batch.
  let fits_burst = bytes <= limits.burst_bytes
  let cost = if fits_burst do
    bytes * nanos_per_second()
  else
    capacity
  end
  let wait_ns = round_up(max_value(0, cost - credit), limits.bytes_per_second)
  let rate_wait_seconds = round_up(wait_ns, nanos_per_second())
  if bytes > max_value(0, limits.daily_bytes - used) do
    let until_midnight_ms = (day + 1) * millis_per_day() - now.unix_ms
    return (current,
      DailyQuotaExceeded(max_value(round_up(until_midnight_ms, 1_000), rate_wait_seconds)))
  end
  if !fits_burst || rate_wait_seconds > 0 do
    return (current, RateLimited(max_value(1, rate_wait_seconds)))
  end
  (ProjectState {
      credit: credit - cost,
      monotonic_ns: monotonic_ns,
      utc_day: day,
      used_bytes: used + bytes
    },
    Admitted)
end
