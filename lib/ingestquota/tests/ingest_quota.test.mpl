from IngestQuota import (
  ActorIngestQuota,
  IngestQuota,
  ProjectLimits,
  QuotaConfig,
  QuotaDecision,
  QuotaError,
  QuotaTime,
  UsageSnapshot,
  start_ingest_quota,
  start_ingest_quota_with_clock,
  utc_day
)

service TestClock do
  fn init(now :: QuotaTime) -> QuotaTime do
    now
  end

  call Read() :: QuotaTime do |now|
    (now, now)
  end

  call Set(next :: QuotaTime) :: Unit do |_now|
    (next, ())
  end
end

fn limits(rate :: Int, burst :: Int, daily :: Int) -> ProjectLimits do
  ProjectLimits { bytes_per_second: rate, burst_bytes: burst, daily_bytes: daily }
end

fn config(a :: ProjectLimits, b :: ProjectLimits, timeout_ms :: Int) -> QuotaConfig do
  QuotaConfig { projects: %{1 => a, 2 => b}, reply_timeout_ms: timeout_ms }
end

fn time(unix_ms :: Int, monotonic_ns :: Int) -> QuotaTime do
  QuotaTime { unix_ms: unix_ms, monotonic_ns: monotonic_ns }
end

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn start(settings :: QuotaConfig,
  initial :: QuotaTime,
  usage :: Option<UsageSnapshot>) -> (ActorIngestQuota, Pid) do
  let clock = TestClock.start(initial)
  let quota = require(start_ingest_quota_with_clock(settings,
    usage,
    fn -> TestClock.read(clock) end))
  (quota, clock)
end

fn admit<Q>(quota :: Q,
  project :: Int,
  bytes :: Int) -> QuotaDecision!QuotaError where Q: IngestQuota do
  quota.admit(project, bytes)
end

test("a project A flood gets rate-limited with Retry-After while project B stays admitted") do
  let (quota, _) = start(config(limits(5, 20, 100), limits(5, 20, 100), 3_000), time(0, 0), None)
  assert_eq(admit(quota, 1, 20), Ok(Admitted))
  for _ in 0..8 do
    let flood = for _ in 0..16 do
      Job.async(fn -> admit(quota, 1, 10) end)
    end
    assert_eq(admit(quota, 2, 1), Ok(Admitted))
    for request in flood do
      assert_eq(require(Job.await(request)), Ok(RateLimited(2)))
    end
  end
  assert_eq(admit(quota, 2, 12), Ok(Admitted))
  assert_eq(admit(quota, 2, 1), Ok(RateLimited(1)))
end

test("concurrent requests cannot overspend a project's daily bytes") do
  let (quota, _) = start(config(limits(1, 100, 16), limits(1, 100, 16), 3_000), time(0, 0), None)
  let calls = for _ in 0..16 do
    Job.async(fn -> admit(quota, 1, 2) end)
  end
  let replies = List.map(calls, fn(request) -> require(Job.await(request)) end)
  assert_eq(List.length(List.filter(replies, fn r -> r == Ok(Admitted) end)), 8)
  assert_eq(List.length(List.filter(replies, fn r -> r == Ok(DailyQuotaExceeded(86_400)) end)), 8)
  assert_eq(admit(quota, 2, 16), Ok(Admitted))
end

test("token refill retains sub-byte credit and rounds Retry-After up") do
  let (quota, clock) = start(config(limits(4, 8, 13), limits(1, 1, 1), 3_000), time(0, 0), None)
  assert_eq(admit(quota, 1, 8), Ok(Admitted))
  assert_eq(admit(quota, 1, 5), Ok(RateLimited(2)))
  TestClock.set(clock, time(100, 100_000_000))
  assert_eq(admit(quota, 1, 1), Ok(RateLimited(1)))
  TestClock.set(clock, time(249, 249_999_999))
  assert_eq(admit(quota, 1, 1), Ok(RateLimited(1)))
  TestClock.set(clock, time(250, 250_000_000))
  assert_eq(admit(quota, 1, 1), Ok(Admitted))
  TestClock.set(clock, time(1_000, 1_000_000_000))
  assert_eq(admit(quota, 1, 3), Ok(Admitted))
  assert_eq(admit(quota, 1, 2), Ok(DailyQuotaExceeded(86_399)))
end

test("the startup snapshot seeds daily bytes for each project and midnight clears them") do
  let midnight = 2 * 86_400_000
  let usage = UsageSnapshot { utc_day: utc_day(midnight - 1), bytes_by_project: %{1 => 8, 2 => 1} }
  let (quota, clock) = start(config(limits(1, 10, 10), limits(1, 12, 12), 3_000),
    time(midnight - 1_001, 0),
    Some(usage))
  assert_eq(admit(quota, 1, 3), Ok(DailyQuotaExceeded(2)))
  assert_eq(admit(quota, 1, 2), Ok(Admitted))
  assert_eq(admit(quota, 2, 11), Ok(Admitted))
  TestClock.set(clock, time(midnight - 1, 0))
  assert_eq(admit(quota, 1, 1), Ok(DailyQuotaExceeded(1)))
  TestClock.set(clock, time(midnight, 0))
  assert_eq(admit(quota, 1, 8), Ok(Admitted))
  assert_eq(admit(quota, 1, 1), Ok(RateLimited(1)))
  TestClock.set(clock, time(midnight - 1, 2_000_000_000))
  assert_eq(admit(quota, 1, 2), Ok(Admitted))
  assert_eq(admit(quota, 1, 1), Ok(DailyQuotaExceeded(86_401)))
end

test("when both limits block a request Retry-After covers both") do
  let midnight = 86_400_000
  let (quota, clock) = start(config(limits(1, 10, 10), limits(1, 1, 1), 3_000),
    time(midnight - 1, 0),
    None)
  assert_eq(admit(quota, 1, 10), Ok(Admitted))
  assert_eq(admit(quota, 1, 8), Ok(DailyQuotaExceeded(8)))
  TestClock.set(clock, time(midnight + 7_999, 8_000_000_000))
  assert_eq(admit(quota, 1, 8), Ok(Admitted))
end

test("older snapshots are ignored and a non-admissible byte count cannot corrupt either limit") do
  let usage = UsageSnapshot { utc_day: 1, bytes_by_project: %{1 => 100} }
  let (quota, _) = start(config(limits(1, 10, 10), limits(1, 1, 1), 3_000),
    time(2 * 86_400_000, 0),
    Some(usage))
  assert_eq(admit(quota, 3, 1), Err(UnknownProject))
  assert_eq(admit(quota, 1, -1), Err(InvalidByteCount))
  assert_eq(admit(quota, 1, 9_223_372_036_854_775_807), Ok(DailyQuotaExceeded(86_400)))
  assert_eq(admit(quota, 1, 10), Ok(Admitted))
end

test("a batch over the burst ceiling is rejected even from a full bucket") do
  let (quota, _) = start(config(limits(3, 10, 100), limits(1, 1, 1), 3_000), time(0, 0), None)
  assert_eq(admit(quota, 1, 11), Ok(RateLimited(1)))
  assert_eq(admit(quota, 1, 10), Ok(Admitted))
end

test("an expired admission returns unavailable and leaves quota for the next request") do
  let valid = limits(1, 10, 10)
  let clock = TestClock.start(time(0, 0))
  let quota = require(start_ingest_quota_with_clock(config(valid, valid, 100),
    None,
    fn do
      let now = TestClock.read(clock)
      if now.unix_ms == 1 do
        Timer.sleep(300)
      end
      now
    end))
  TestClock.set(clock, time(1, 0))
  assert_eq(admit(quota, 1, 10), Err(QuotaUnavailable))
  TestClock.set(clock, time(2, 0))
  Timer.sleep(350)
  assert_eq(admit(quota, 1, 10), Ok(Admitted))
end

test("invalid startup inputs fail and a production-clock actor admits valid bytes") do
  let valid = limits(1, 1, 1)
  let clock = fn -> time(0, 0) end
  case start_ingest_quota_with_clock(config(limits(0, 1, 1), valid, 3_000), None, clock) do
    Err(message) -> assert_eq(message, "invalid quota limits for project 1")
    Ok(_) -> assert(false)
  end
  case start_ingest_quota_with_clock(config(valid, valid, 0), None, clock) do
    Err(message) -> assert_eq(message, "invalid quota reply timeout")
    Ok(_) -> assert(false)
  end
  let future = UsageSnapshot { utc_day: 1, bytes_by_project: %{} }
  case start_ingest_quota_with_clock(config(valid, valid, 3_000), Some(future), clock) do
    Err(message) -> assert_eq(message, "invalid usage snapshot day")
    Ok(_) -> assert(false)
  end
  let negative = UsageSnapshot { utc_day: 0, bytes_by_project: %{1 => -1} }
  case start_ingest_quota_with_clock(config(valid, valid, 3_000), Some(negative), clock) do
    Err(message) -> assert_eq(message, "negative usage for project 1")
    Ok(_) -> assert(false)
  end
  let quota = require(start_ingest_quota(config(valid, valid, 3_000), None))
  assert_eq(admit(quota, 1, 1), Ok(Admitted))
end
