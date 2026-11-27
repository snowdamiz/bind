from GithubAttempt import GithubAttempt, GithubStep, GithubOutcome, run_github_attempt
from GithubBudgetPolicy import (
  GithubClock,
  GithubWindow,
  GithubWork,
  next_eligibility,
  retry_eligibility
)
from RepoCheckout import (
  CheckoutEviction,
  StagedTarballReceipt,
  TarballAdmission,
  TarballAdmissionTarget,
  admit_authorized_tarball,
  evict_repository_checkouts,
  expire_checkouts,
  with_checkout
)

fn number(value :: String) -> Int do
  case String.to_int(value) do
    Some(parsed) -> parsed
    None -> panic("expected integer")
  end
end

fn setting(name :: String, default :: String) -> Int do
  number(Env.get(name, default))
end

fn fake_ms(path :: String) -> Int do
  case File.read(path) do
    Ok(value) -> number(value)
    Err(error) -> panic(error)
  end
end

fn fake_clock(path :: String, now_ms :: Int) -> GithubClock do
  GithubClock {
    utc_ms: fn -> now_ms + fake_ms(path) end,
    monotonic_ns: fn -> fake_ms(path) * 1000000 end,
    sleep_ms: fn delay do
      case File.write(path, "#{fake_ms(path) + delay}") do
        Ok(_) -> ()
        Err(error) -> panic(error)
      end
    end
  }
end

fn header(headers :: Map<String, String>, name :: String, value :: String) -> Map<String, String> do
  if value == "" do
    headers
  else
    Map.put(headers, name, value)
  end
end

fn fake_reply(clock_path :: String, index :: Int) -> HttpResponse!String do
  println("CALL #{fake_ms(clock_path)}")
  if index == setting("HOLD_CALL", "-1") do
    let signal = Env.get("HOLD_SIGNAL", "")
    if signal != "" do
      let _ = File.write(signal, "ready")?
      ()
    end
    let _ = IO.read_line()?
    ()
  end
  if index == setting("FAIL_CALL", "-1") do
    return Err("stub transport failed")
  end
  let headers = if index == 0 do
    %{}
      |> header("x-ratelimit-remaining", Env.get("REMAINING", ""))
      |> header("x-ratelimit-reset", Env.get("RESET", ""))
      |> header("retry-after", Env.get("RETRY", ""))
  else
    %{}
  end
  let status = setting("HTTP_STATUS", "200")
  Ok(HttpResponse { status: status, headers: headers, body: "", body_bytes: Bytes.from_utf8("") })
end

fn run_attempt(installation :: Int,
  tier :: String,
  count :: Int,
  clock_path :: String,
  now_ms :: Int) -> String!String do
  let work = if tier == "background" do
    Background
  else
    Interactive
  end
  let attempt = GithubAttempt {
    installation: installation,
    work: work,
    failed_attempts: setting("FAILED", "0"),
    clock: fake_clock(clock_path, now_ms)
  }
  let outcome = run_github_attempt(Env.get("FIXTURE_DB", ""),
    attempt,
    0,
    fn index, _ do
      if index == count do
        Ok(GithubDone(index))
      else
        Ok(GithubRequest(index + 1, fn -> fake_reply(clock_path, index) end))
      end
    end)?
  case outcome do
    GithubComplete(value) -> Ok("DONE #{value}")
    GithubReschedule(at) -> Ok("DEFER #{at}")
  end
end

fn check_policy(now :: Int) -> String!String do
  let first = now + 1000
  let second = now + 2000
  let window = GithubWindow { remaining: 1000, reset_ms: first, retry_ms: 0 }
  let blocked = GithubWindow { remaining: 100, reset_ms: first, retry_ms: second }
  if next_eligibility(now, Background, window) != first
    || next_eligibility(now, Interactive, window) != now
    || next_eligibility(first, Background, window) != first
    || next_eligibility(now, Interactive, blocked) != second
    || retry_eligibility(429,
      %{"retry-after" => "bad", "x-ratelimit-reset" => "#{first / 1000}"},
      now,
      0) != Some(first)
    || retry_eligibility(403, %{"retry-after" => "-1"}, now, 2) != Some(now + 240000)
    || retry_eligibility(401, %{"retry-after" => "20"}, now, 0) != None do
    Err("eligibility policy mismatch")
  else
    Ok("POLICY")
  end
end

fn eviction(root :: String, repo :: String) -> String!String do
  case evict_repository_checkouts(root, repo)? do
    CheckoutEvictionComplete -> Ok("EVICTED")
    CheckoutEvictionRetry -> Ok("RETRY")
  end
end

fn admission(root :: String, repo :: String, sha :: String,
  receipt_repo :: String, receipt_sha :: String, attempt :: String, directory :: String) -> String!String do
  let target = TarballAdmissionTarget { repository_id: number(repo), commit_sha: sha }
  let receipt = StagedTarballReceipt {
    repository_id: receipt_repo,
    commit_sha: receipt_sha,
    attempt_id: attempt,
    checkout_directory: directory
  }
  case admit_authorized_tarball(root, target, receipt)? do
    TarballPublished -> Ok("PUBLISHED")
    TarballAlreadyAvailable -> Ok("AVAILABLE")
    TarballRestageRequired -> Ok("RESTAGE")
    TarballAdmissionRetry -> Ok("RETRY")
  end
end

fn run(args :: List<String>) -> String!String do
  case args do
    ["evict", root, repo] -> eviction(root, repo)
    ["evict-nul", root, repo] -> eviction(root, repo <> "\0suffix")
    ["admit", root, repo, sha, receipt_repo, receipt_sha, attempt, directory] ->
      admission(root, repo, sha, receipt_repo, receipt_sha, attempt, directory)
    ["admit-nul", root, repo, sha, attempt, directory] ->
      admission(root, repo, sha, repo, sha, attempt, directory <> "\0suffix")
    ["sweep", root, now] ->
      let removed = expire_checkouts(root, number(now))?
      Ok("REMOVED #{removed}")
    ["hold", root, repo, sha] ->
      case with_checkout(root,
        number(repo),
        sha,
        fn path do
          println("HELD #{path}")
          let _ = IO.read_line()?
          File.read("#{path}/file")
        end)? do
        None -> Ok("MISS")
        Some(contents) -> Ok("READ #{contents}")
      end
    ["attempt", installation, tier, count, clock_path, now] ->
      run_attempt(number(installation), tier, number(count), clock_path, number(now))
    ["policy", now] -> check_policy(number(now))
    _ -> Err("unknown fixture command")
  end
end

fn main() do
  case run(List.drop(Env.args(), 1)) do
    Ok(output) -> println(output)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
