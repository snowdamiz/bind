pub type GithubWork do
  Background
  Interactive
end

pub struct GithubWindow do
  remaining :: Int
  reset_ms :: Int
  retry_ms :: Int
end

pub struct GithubObservation do
  remaining :: Int
  reset_ms :: Int
  charged_after :: Int
end

pub struct GithubClock do
  utc_ms :: Fun() -> Int
  monotonic_ns :: Fun() -> Int
  sleep_ms :: Fun(Int) -> Unit
end

pub fn system_github_clock() -> GithubClock do
  GithubClock {
    utc_ms: fn -> DateTime.to_unix_ms(DateTime.utc_now()) end,
    monotonic_ns: fn -> Monotonic.now_nanos() end,
    sleep_ms: fn ms -> Timer.sleep(ms) end
  }
end

pub fn remaining_floor(work :: GithubWork) -> Int do
  case work do
    Background -> 1000
    Interactive -> 100
  end
end

# Returns the earliest wall-clock time at which the request may be reconsidered.
pub fn next_eligibility(now_ms :: Int, work :: GithubWork, window :: GithubWindow) -> Int do
  let budget_ready = if window.remaining <= remaining_floor(work) && window.reset_ms > now_ms do
    window.reset_ms
  else
    now_ms
  end
  max_time(budget_ready, window.retry_ms)
end

fn max_time(left :: Int, right :: Int) -> Int do
  if left > right do
    left
  else
    right
  end
end

fn seconds_header(headers :: Map<String, String>, name :: String) -> Option<Int> do
  if !Map.has_key(headers, name) do
    return None
  end
  let value = String.trim(Map.get(headers, name))
  if Regex.is_match(~r/\A[0-9]{1,12}\z/, value) do
    String.to_int(value)
  else
    None
  end
end

pub fn budget_observation(headers :: Map<String, String>,
  now_ms :: Int) -> Option<GithubObservation> do
  case (seconds_header(headers, "x-ratelimit-remaining"),
    seconds_header(headers, "x-ratelimit-reset")) do
    (Some(remaining), Some(reset)) when reset * 1000 > now_ms ->
      Some(GithubObservation { remaining: remaining, reset_ms: reset * 1000, charged_after: 0 })
    _ -> None
  end
end

pub fn retry_eligibility(status :: Int,
  headers :: Map<String, String>,
  now_ms :: Int,
  failed_attempts :: Int) -> Option<Int> do
  if status != 403 && status != 429 do
    return None
  end
  case seconds_header(headers, "retry-after") do
    Some(seconds) -> return Some(now_ms + seconds * 1000)
    None -> ()
  end
  case seconds_header(headers, "x-ratelimit-reset") do
    Some(reset) when reset * 1000 > now_ms -> return Some(reset * 1000)
    _ -> ()
  end
  Some(now_ms + backoff(60000, failed_attempts, 253402300799999 - now_ms))
end

fn backoff(delay :: Int, remaining :: Int, available :: Int) -> Int do
  if delay > available || (remaining > 0 && delay > available / 2) do
    available
  else if remaining <= 0 do
    delay
  else
    backoff(delay * 2, remaining - 1, available)
  end
end

pub fn merge_observation(previous :: Option<GithubObservation>,
  observed :: Option<GithubObservation>,
  charged :: Bool) -> Option<GithubObservation> do
  let carried = case previous do
    Some(last) when charged && last.remaining > 0 ->
      Some(GithubObservation {
        remaining: last.remaining,
        reset_ms: last.reset_ms,
        charged_after: last.charged_after + 1
      })
    _ -> previous
  end
  case (carried, observed) do
    (_, None) -> carried
    (Some(old), Some(fresh)) when old.reset_ms > fresh.reset_ms -> carried
    (Some(old), Some(fresh)) when old.reset_ms == fresh.reset_ms
      && observation_remaining(old) < fresh.remaining ->
      carried
    _ -> observed
  end
end

pub fn observation_remaining(value :: GithubObservation) -> Int do
  if value.remaining <= value.charged_after do
    0
  else
    value.remaining - value.charged_after
  end
end
