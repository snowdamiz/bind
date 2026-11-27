from GithubBudgetPolicy import (
  GithubWork,
  GithubClock,
  GithubObservation,
  budget_observation,
  merge_observation,
  observation_remaining,
  retry_eligibility
)
from GithubBudgetStore import (
  RequestAdmission,
  admit_request,
  publish_budget,
  refund_not_modified,
  take_installation_slot
)

pub struct GithubAttempt do
  installation :: Int
  work :: GithubWork
  failed_attempts :: Int
  clock :: GithubClock
end

pub type GithubStep<S, T> do
  GithubRequest(S, Fun() -> HttpResponse!String)
  GithubDone(T)
end

pub type GithubOutcome<T> do
  GithubComplete(T)
  GithubReschedule(Int)
end

struct AttemptProgress<S> do
  state :: S
  response :: Option<HttpResponse>
  last_start :: Option<Int>
  observed :: Option<GithubObservation>
  calls :: Int
end

fn pace(clock :: GithubClock, last :: Option<Int>) -> Unit!String do
  let monotonic = clock.monotonic_ns
  let now = monotonic()
  case last do
    Some(start) when now - start < 100000000 ->
      let sleep = clock.sleep_ms
      sleep((100000000 - (now - start) + 999999) / 1000000)
      if monotonic() - start < 100000000 do
        Err("GitHub pacing clock did not advance")
      else
        Ok(())
      end
    _ -> Ok(())
  end
end

fn finish<T>(conn :: borrow PgConn,
  attempt :: GithubAttempt,
  observed :: Option<GithubObservation>,
  retry_ms :: Int,
  outcome :: GithubOutcome<T>!String) -> GithubOutcome<T>!String do
  let utc = attempt.clock.utc_ms
  publish_budget(conn, attempt.installation, utc(), observed, retry_ms)?
  outcome
end

fn send_requests<S, T>(conn :: borrow PgConn,
  attempt :: GithubAttempt,
  progress :: AttemptProgress<S>,
  step :: Fun(S, Option<HttpResponse>) -> GithubStep<S, T>!String) -> GithubOutcome<T>!String do
  let action = case step(progress.state, progress.response) do
    Err(error) -> return finish(conn, attempt, progress.observed, 0, Err(error))
    Ok(GithubDone(value)) ->
      return finish(conn, attempt, progress.observed, 0, Ok(GithubComplete(value)))
    Ok(GithubRequest(next, request)) -> (next, request)
  end
  case pace(attempt.clock, progress.last_start) do
    Err(error) -> return finish(conn, attempt, progress.observed, 0, Err(error))
    Ok(_) -> ()
  end
  let utc = attempt.clock.utc_ms
  let (reset, version) = case admit_request(conn, attempt.installation, attempt.work, utc()) do
    Err(error) -> return finish(conn, attempt, progress.observed, 0, Err(error))
    Ok(RequestDeferred(at)) ->
      return finish(conn, attempt, progress.observed, 0, Ok(GithubReschedule(at)))
    Ok(RequestAdmitted(reset, version)) -> (reset, version)
  end
  let (next, request) = action
  let monotonic = attempt.clock.monotonic_ns
  let last_start = Some(monotonic())
  let reply = case request() do
    Err(error) -> return finish(conn, attempt, progress.observed, 0, Err(error))
    Ok(reply) -> reply
  end
  let now_ms = utc()
  let reading = budget_observation(reply.headers, now_ms)
  let observed = merge_observation(progress.observed, reading, reply.status != 304)
  if reply.status == 304 do
    case refund_not_modified(conn, attempt.installation, reset, version) do
      Err(error) -> return finish(conn, attempt, observed, 0, Err(error))
      Ok(_) -> ()
    end
  end
  case retry_eligibility(reply.status, reply.headers, now_ms, attempt.failed_attempts) do
    Some(at) -> return finish(conn, attempt, observed, at, Ok(GithubReschedule(at)))
    None -> ()
  end
  let calls = progress.calls + 1
  # At most four attempts can each have 25 calls between publications.
  let near_floor = case observed do
    Some(value) -> observation_remaining(value) <= 1100
    None -> false
  end
  let (pending, batch_calls) = if calls == 25 || near_floor do
    publish_budget(conn, attempt.installation, now_ms, observed, 0)?
    (None, 0)
  else
    (observed, calls)
  end
  send_requests(conn,
    attempt,
    AttemptProgress {
      state: next,
      response: Some(reply),
      last_start: last_start,
      observed: pending,
      calls: batch_calls
    },
    step)
end

# Each request thunk performs one API call. The dedicated session holds the
# advisory slot from before the first request until every result is settled.
pub fn run_github_attempt<S, T>(database_url :: String,
  attempt :: GithubAttempt,
  initial :: S,
  step :: Fun(S, Option<HttpResponse>) -> GithubStep<S, T>!String) -> GithubOutcome<T>!String do
  let utc = attempt.clock.utc_ms
  let now = utc()
  if attempt.installation <= 0 || attempt.failed_attempts < 0 || now < 0 || now > 253402300799999 do
    return Err("invalid GitHub attempt")
  end
  let conn = Pg.connect(database_url)?
  let result = case take_installation_slot(conn, attempt.installation) do
    Err(error) -> Err("GitHub installation slot: #{error}")
    Ok(false) -> Ok(GithubReschedule(now + 1000))
    Ok(true) -> send_requests(conn,
      attempt,
      AttemptProgress {
        state: initial,
        response: None,
        last_start: None,
        observed: None,
        calls: 0
      },
      step)
  end
  Pg.close(conn)
  result
end
