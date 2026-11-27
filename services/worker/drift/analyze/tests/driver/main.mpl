from DriftAnalyze import (
  AuthorizedDriftPull,
  DriftAnalyzeOutcome,
  DriftForkPolicy,
  run_drift_analysis
)
from DriftPinnedIndex import DriftExtractedFile, DriftEvidenceStop, DriftFilePin, DriftFileRevision
from DriftReports import DriftReportPublication
from DriftServiceScope import DriftServiceRequest
from GithubAttempt import GithubAttempt, GithubOutcome
from GithubBudgetPolicy import GithubWork, system_github_clock
from IncrementalCheckout import RepositoryScope

fn get(path :: String, limit :: Int) -> HttpResponse!String do
  let origin = Env.get("DRIFT_FIXTURE_ORIGIN", "")
  if !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin) do
    return Err("expected loopback origin")
  end
  Http.build(:get, origin <> path)
    |> Http.max_response_bytes(limit)
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.send()
end

fn pull_get(repo :: RepositoryScope, target :: String, limit :: Int) -> HttpResponse!String do
  if repo.installation_id != 701 || repo.repository_id != 901 do
    return Err("wrong fixture origin grant")
  end
  get("/repositories/#{repo.repository_id}#{target}", limit)
end

fn source_index(pin :: DriftFilePin) -> GithubOutcome<Option<DriftExtractedFile>>!String do
  let (side, source_id) = case pin.revision do
    MergeBaseFile -> ("base", pin.origin_repo_id)
    OriginHeadFile -> ("head", pin.origin_repo_id)
    ForkHeadFile(id) -> ("fork", id)
  end
  let reply = get("/fixture/source/#{pin.installation_id}/#{pin.origin_repo_id}/#{side}/#{source_id}/#{pin.commit_sha}/#{pin.project_id}/#{pin.deletion_epoch}/#{pin.extractor_version}/#{pin.path}",
    1048576)?
  case reply.status do
    404 -> Ok(GithubComplete(None))
    429 -> Ok(GithubReschedule(1800000005000))
    200 ->
      let parsed = Json.parse(reply.body)?
      let sha = Json.as_string(Json.object_get(parsed, "commit")?)?
      let blob = Json.as_string(Json.object_get(parsed, "blob")?)?
      let sites = Json.encode(Json.object_get(parsed, "sites")?)
      Ok(GithubComplete(Some(DriftExtractedFile {
        pin: %{pin | commit_sha: sha},
        blob_sha: blob,
        callsites_json: sites
      })))
    _ -> Err("unexpected fixture source response")
  end
end

fn describe(outcome :: DriftAnalyzeOutcome) -> String do
  case outcome do
    DriftAnalyzePublication(Published(receipt)) -> "published #{receipt.report_id} #{receipt.deletion_epoch}"
    DriftAnalyzePublication(AlreadyPublished(receipt)) -> "replayed #{receipt.report_id} #{receipt.deletion_epoch}"
    DriftAnalyzePublication(AuthorityChanged) -> "publication authority changed"
    DriftAnalyzePublication(Superseded) -> "admission superseded"
    DriftAnalyzePublication(PullChanged) -> "publication pull changed"
    DriftAnalyzeClosed -> "closed"
    DriftAnalyzeSuperseded -> "head changed"
    DriftAnalyzeChanged -> "pull changed"
    DriftAnalyzeForkIgnored -> "fork ignored"
    DriftAnalyzeUnavailable(DriftPinnedFileUnavailable(_)) -> "source unavailable"
    DriftAnalyzeUnavailable(DriftAuthorityUnavailable) -> "authority unavailable"
    DriftAnalyzeUnavailable(DriftMergeBaseUnavailable) -> "merge base unavailable"
    DriftAnalyzeUnavailable(DriftHeadRepositoryUnavailable) -> "head repository unavailable"
    DriftAnalyzeUnavailable(DriftPinnedFileTooLarge(_)) -> "index too large"
    DriftAnalyzeUnavailable(_) -> "unexpected unavailable result"
    DriftAnalyzeReschedule(at) -> "reschedule #{at}"
  end
end

fn run() -> Unit!String do
  let repo = RepositoryScope { installation_id: 701, repository_id: 901 }
  let scope = DriftServiceRequest {
    org_id: Env.get("DRIFT_FIXTURE_ORG", ""),
    project_id: 71,
    repository: repo
  }
  let number = Option.ok_or(String.to_int(Env.get("DRIFT_FIXTURE_PULL", "")),
    "invalid fixture pull number")?
  let policy = if Env.get("DRIFT_FIXTURE_FORKS", "") == "ignore" do
    IgnoreForks
  else
    AnalyzeForks
  end
  let request = AuthorizedDriftPull {
    scope: scope,
    pull_number: number,
    expected_head: None,
    extractor_version: 2,
    forks: policy
  }
  let attempt = GithubAttempt {
    installation: repo.installation_id,
    work: Background,
    failed_attempts: 0,
    clock: system_github_clock()
  }
  let db = Env.get("DRIFT_FIXTURE_DB", "")
  if !Regex.is_match(~r/\Apostgresql:\/\/bind_worker@127\.0\.0\.1:[0-9]+\/bind_test\?sslmode=disable\z/,
    db) do
    return Err("expected disposable worker database")
  end
  let pool = Pool.open(db, 1, 1, 5000)?
  let result = run_drift_analysis(pool, db, attempt, request, pull_get, source_index)
  Pool.close(pool)
  println(describe(result?))
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end
