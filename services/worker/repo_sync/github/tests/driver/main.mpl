from RepoSyncGithub import RepoSyncRead, read_repo_sync_head
from GithubAttempt import GithubAttempt, GithubOutcome
from GithubBudgetPolicy import GithubClock, GithubWork, system_github_clock
from IncrementalCheckout import RepositoryScope

fn fixture_get(repository :: RepositoryScope,
  path :: String,
  limit :: Int) -> HttpResponse!String do
  if repository.installation_id != 9007199254740993
    || repository.repository_id != 9007199254740995 do
    panic("wrong repository scope")
  end
  let metadata_path = "/repositories/#{repository.repository_id}"
  if (path == metadata_path && limit != 262144) || (path != metadata_path && limit != 32768) do
    panic("wrong response limit")
  end
  let origin = Env.get("FIXTURE_ORIGIN", "")
  if !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin) do
    panic("the gate only accepts a loopback origin")
  end
  let transport_limit = if Env.get("FIXTURE_LOOSE_LIMIT", "") == "1" do
    2 * limit
  else
    limit
  end
  Http.build(:get, "#{origin}#{path}")
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("X-GitHub-Api-Version", "2026-03-10")
    |> Http.max_response_bytes(transport_limit)
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.send()
end

fn run() -> Unit!String do
  let scope = RepositoryScope { installation_id: 9007199254740993, repository_id: 9007199254740995 }
  let installation = if Env.get("FIXTURE_WRONG_INSTALLATION", "") == "1" do
    scope.installation_id + 1
  else
    scope.installation_id
  end
  let system = system_github_clock()
  let attempt = GithubAttempt {
    installation: installation,
    work: Background,
    failed_attempts: 2,
    clock: GithubClock {
      utc_ms: fn -> 1800000000000 end,
      monotonic_ns: system.monotonic_ns,
      sleep_ms: system.sleep_ms
    }
  }
  let db = Env.get("FIXTURE_DB", "")
  let git_ref = Env.get("FIXTURE_REF", "refs/heads/main")
  case read_repo_sync_head(db, attempt, scope, git_ref, fixture_get)? do
    GithubReschedule(at) -> println("RESCHEDULE #{at}")
    GithubComplete(RepoSyncCurrent(head)) ->
      let ids = head.commit.repository
      let visibility = if head.private do
        "private"
      else
        "public"
      end
      println("HEAD #{ids.installation_id} #{ids.repository_id} #{head.full_name} #{head.default_ref} #{head.tracked_ref} #{head.commit.sha} #{visibility}")
    GithubComplete(RepoSyncRepositoryNotFound) -> println("REPOSITORY NOT FOUND")
    GithubComplete(RepoSyncBranchUnavailable(status)) -> println("BRANCH UNAVAILABLE #{status}")
    GithubComplete(RepoSyncArchived) -> println("ARCHIVED")
    GithubComplete(RepoSyncDisabled) -> println("DISABLED")
    GithubComplete(RepoSyncAccessUncertain) -> println("ACCESS UNCERTAIN")
  end
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(error) -> panic(error)
  end
end
