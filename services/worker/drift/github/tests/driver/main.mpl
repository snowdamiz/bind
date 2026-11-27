from DriftGithub import (
  DriftPull, DriftPullResult, DriftFileStatus, read_drift_pull, recheck_drift_pull
)
from IncrementalCheckout import RepositoryScope
from GithubBudgetPolicy import GithubClock, GithubWork, system_github_clock
from GithubAttempt import GithubAttempt, GithubOutcome

fn get(repository :: RepositoryScope, target :: String, limit :: Int) -> HttpResponse!String do
  if repository.installation_id != 9007199254740993 || repository.repository_id != 9007199254740995 do
    panic("wrong repository scope")
  end
  let origin = Env.get("FIXTURE_ORIGIN", "")
  if !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin) do
    panic("the gate only accepts a loopback origin")
  end
  Http.build(:get, "#{origin}/repositories/#{repository.repository_id}#{target}")
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("X-GitHub-Api-Version", "2026-03-10")
    |> Http.max_response_bytes(limit)
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.send()
end

fn file_status(status :: DriftFileStatus) -> String do
  case status do
    Added -> "added"
    Removed -> "removed"
    Modified -> "modified"
    Renamed -> "renamed"
    Copied -> "copied"
    Changed -> "changed"
    Unchanged -> "unchanged"
  end
end

fn run() -> Unit!String do
  let scope = RepositoryScope { installation_id: 9007199254740993, repository_id: 9007199254740995 }
  let expected_head = case Env.get("FIXTURE_EXPECTED_HEAD", "") do
    "" -> None
    sha -> Some(sha)
  end
  let pull = DriftPull {
    repository: scope, number: 42, expected_head: expected_head
  }
  let system = system_github_clock()
  let attempt = GithubAttempt {
    installation: scope.installation_id,
    work: Background,
    failed_attempts: 2,
    clock: GithubClock { utc_ms: fn -> 1800000000000 end, monotonic_ns: system.monotonic_ns, sleep_ms: system.sleep_ms }
  }
  let db = Env.get("FIXTURE_DB", "")
  let outcome = read_drift_pull(db, attempt, pull, get)?
  case outcome do
    GithubReschedule(at) -> println("RESCHEDULE #{at}")
    GithubComplete(DriftClosed) -> println("CLOSED")
    GithubComplete(DriftSuperseded) -> println("SUPERSEDED")
    GithubComplete(DriftChanged) -> println("CHANGED")
    GithubComplete(DriftCurrent(snapshot)) ->
      let fence = snapshot.fence
      let merge_base = Option.unwrap_or(snapshot.merge_base_sha, "-")
      let head_repo = Option.unwrap_or(fence.head.repository_id, 0)
      println("CURRENT #{fence.head.sha} #{fence.base.sha} #{merge_base} #{head_repo} #{fence.changed_files}")
      for file in snapshot.files do
        let previous = Option.unwrap_or(file.previous_filename, "-")
        println("#{file_status(file.status)} #{file.filename} #{previous}")
      end
      if Env.get("FIXTURE_RECHECK", "") == "1" do
        let guard = recheck_drift_pull(db, attempt, fence, get)?
        case guard do
          GithubReschedule(at) -> println("RECHECK RESCHEDULE #{at}")
          GithubComplete(DriftClosed) -> println("RECHECK CLOSED")
          GithubComplete(DriftSuperseded) -> println("RECHECK SUPERSEDED")
          GithubComplete(DriftChanged) -> println("RECHECK CHANGED")
          GithubComplete(DriftCurrent(_)) -> println("RECHECK CURRENT")
        end
      end
  end
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(error) -> panic(error)
  end
end
