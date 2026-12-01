from IngestQuota import (
  ActorIngestQuota,
  IngestQuota,
  ProjectLimits,
  QuotaConfig,
  QuotaDecision,
  QuotaError,
  QuotaTime,
  UsageSnapshot,
  daily_usage,
  max_value,
  quota_admitted,
  refill_credit,
  reserve_budget,
  round_up,
  start_ingest_quota,
  start_ingest_quota_with_clock,
  utc_day,
  valid_project_limits,
  valid_quota_time,
  valid_reply_timeout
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

test("project A spends its small synthetic bucket while B retains independent credit") do
  let (quota, clock) = start(config(limits(200, 400, 1_200), limits(200, 400, 1_200), 3_000),
    time(0, 0), None)
  assert_eq(admit(quota, 1, 400), Ok(Admitted))
  assert_eq(admit(quota, 1, 400), Ok(RateLimited(2)))
  assert_eq(admit(quota, 2, 200), Ok(Admitted))
  assert_eq(admit(quota, 1, 200), Ok(RateLimited(1)))
  assert_eq(admit(quota, 2, 200), Ok(Admitted))
  TestClock.set(clock, time(1_000, 1_000_000_000))
  assert_eq(admit(quota, 1, 200), Ok(Admitted))
  assert_eq(admit(quota, 2, 200), Ok(Admitted))
end

test("concurrent requests cannot overspend a project's daily bytes") do
  let (quota, _) = start(config(limits(200, 1_200, 400), limits(200, 1_200, 400), 3_000),
    time(0, 0), None)
  let calls = for _ in 0..3 do
    Job.async(fn -> admit(quota, 1, 200) end)
  end
  let replies = List.map(calls, fn(request) -> require(Job.await(request)) end)
  assert_eq(List.length(List.filter(replies, fn r -> r == Ok(Admitted) end)), 2)
  assert_eq(List.length(List.filter(replies, fn r -> r == Ok(DailyQuotaExceeded(86_400)) end)), 1)
  assert_eq(admit(quota, 2, 400), Ok(Admitted))
end

test("the compiled reservation primitive rejects invalid or excessive usage before adding") do
  let largest = 9_223_372_036_854_775_807
  assert_eq(reserve_budget(10, 4, 6), 10)
  assert_eq(reserve_budget(10, 4, 7), -1)
  assert_eq(reserve_budget(10, 10, 0), 10)
  assert_eq(reserve_budget(10, 11, 0), -1)
  assert_eq(reserve_budget(-1, 0, 0), -1)
  assert_eq(reserve_budget(10, -1, 0), -1)
  assert_eq(reserve_budget(10, 0, -1), -1)
  assert_eq(reserve_budget(largest, largest - 1, 1), largest)
  assert_eq(reserve_budget(largest, largest, 1), -1)
  assert_eq(reserve_budget(10, 0, largest), -1)
  # Fixed-point token consumption uses the same primitive.
  assert_eq(reserve_budget(8_000_000_000, 6_500_000_000, 1_000_000_000), 7_500_000_000)
  assert_eq(reserve_budget(8_000_000_000, 6_500_000_000, 2_000_000_000), -1)
  assert(quota_admitted(true, 10, 8_000_000_000))
  assert(!quota_admitted(false, 10, 8_000_000_000))
  assert(!quota_admitted(true, -1, 8_000_000_000))
  assert(!quota_admitted(true, 10, -1))
end

test("compiled rounding and refill preserve fractional credit and saturate without overflow") do
  let largest = 9_223_372_036_854_775_807
  assert_eq(round_up(0, 4), 0)
  assert_eq(round_up(5, 0), 0)
  assert_eq(round_up(-1, 4), 0)
  assert_eq(round_up(8, 4), 2)
  assert_eq(round_up(9, 4), 3)
  assert_eq(round_up(largest, 2), 4_611_686_018_427_387_904)
  assert_eq(refill_credit(8_000_000_000, 0, 249_999_999, 4), 999_999_996)
  assert_eq(refill_credit(8_000_000_000, 999_999_996, 1, 4), 1_000_000_000)
  assert_eq(refill_credit(10, 1, 2, 4), 9)
  assert_eq(refill_credit(10, 1, 3, 4), 10)
  assert_eq(refill_credit(largest, 0, largest, largest), largest)
  assert_eq(refill_credit(10, 11, 1, 1), 0)
  assert_eq(refill_credit(10, 0, 1, 0), 0)
end

test("compiled configuration and clock guards respect signed Int bounds and day rollover") do
  assert(valid_reply_timeout(1))
  assert(valid_reply_timeout(9_223_372_036_854))
  assert(!valid_reply_timeout(9_223_372_036_855))
  assert(!valid_reply_timeout(0))
  assert(valid_project_limits(1, 9_223_372_036, 0))
  assert(!valid_project_limits(1, 9_223_372_037, 0))
  assert(!valid_project_limits(1, 1, -1))
  assert(!valid_project_limits(0, 1, 1))
  assert(valid_quota_time(9_223_372_036_768_375_807, 0))
  assert(!valid_quota_time(9_223_372_036_768_375_808, 0))
  assert(!valid_quota_time(0, -1))
  assert(!valid_quota_time(-1, 0))
  assert_eq(utc_day(86_399_999), 0)
  assert_eq(utc_day(86_400_000), 1)
  assert_eq(max_value(2, 1), 2)
  assert_eq(max_value(1, 2), 2)
  assert_eq(daily_usage(2, 1, 7), 7)
  assert_eq(daily_usage(2, 2, 7), 7)
  assert_eq(daily_usage(2, 3, 7), 0)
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

test("a same-day seed already above quota denies even an empty reservation until the next day") do
  let usage = UsageSnapshot { utc_day: 0, bytes_by_project: %{1 => 11} }
  let (quota, clock) = start(config(limits(1, 10, 10), limits(1, 10, 10), 3_000),
    time(86_399_999, 0), Some(usage))
  assert_eq(admit(quota, 1, 0), Ok(DailyQuotaExceeded(1)))
  assert_eq(admit(quota, 1, 1), Ok(DailyQuotaExceeded(1)))
  assert_eq(admit(quota, 2, 10), Ok(Admitted))
  TestClock.set(clock, time(86_400_000, 0))
  assert_eq(admit(quota, 1, 10), Ok(Admitted))
end

test("a regressing monotonic clock does not refill twice and an invalid clock does not reserve") do
  let (quota, clock) = start(config(limits(2, 4, 10), limits(1, 1, 1), 3_000),
    time(0, 0), None)
  assert_eq(admit(quota, 1, 4), Ok(Admitted))
  TestClock.set(clock, time(1_000, 1_000_000_000))
  assert_eq(admit(quota, 1, 2), Ok(Admitted))
  TestClock.set(clock, time(500, 500_000_000))
  assert_eq(admit(quota, 1, 1), Ok(RateLimited(1)))
  TestClock.set(clock, time(1_000, 1_000_000_000))
  assert_eq(admit(quota, 1, 1), Ok(RateLimited(1)))
  TestClock.set(clock, time(1_500, -1))
  assert_eq(admit(quota, 1, 1), Err(QuotaUnavailable))
  TestClock.set(clock, time(1_500, 1_500_000_000))
  assert_eq(admit(quota, 1, 1), Ok(Admitted))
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
