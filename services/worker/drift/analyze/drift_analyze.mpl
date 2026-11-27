from DriftGithub import (
  DriftPull,
  DriftPullResult,
  DriftGithubGet,
  read_drift_pull,
  recheck_drift_pull
)
from DriftImpact import DriftRegistryLookup, classify_drift_impact
from DriftPairing import MappedFile, pair_file
from DriftPinnedIndex import (
  DriftDecodedFile,
  DriftEvidenceStop,
  DriftFilePin,
  DriftFileRevision,
  DriftSourceIndex,
  read_pinned_drift_file
)
from DriftRegistry import read_drift_registry
from DriftReports import (
  GitHubPullObservation,
  DriftReport,
  DriftReportAdmission,
  DriftReportPull,
  DriftReportPublication,
  ReportFinding,
  begin_report,
  publish_report,
  read_report_receipt
)
from DriftServiceScope import (
  DriftServiceRequest,
  DriftServiceRead,
  DriftScopedPull,
  read_drift_service_scope
)
from GithubAttempt import GithubAttempt, GithubOutcome
from IncrementalCheckout import RepositoryScope

pub type DriftForkPolicy do
  AnalyzeForks
  IgnoreForks
end

pub struct AuthorizedDriftPull do
  scope :: DriftServiceRequest
  pull_number :: Int
  expected_head :: Option<String>
  extractor_version :: Int
  forks :: DriftForkPolicy
end

pub type DriftAnalyzeOutcome do
  DriftAnalyzePublication(DriftReportPublication)
  DriftAnalyzeClosed
  DriftAnalyzeSuperseded
  DriftAnalyzeChanged
  DriftAnalyzeForkIgnored
  DriftAnalyzeUnavailable(DriftEvidenceStop)
  DriftAnalyzeReschedule(Int)
end

fn file_pin(scoped :: DriftScopedPull,
  revision :: DriftFileRevision,
  commit_sha :: String,
  path :: String,
  version :: Int) -> DriftFilePin do
  let scope = scoped.request
  DriftFilePin {
    org_id: scope.org_id,
    project_id: scope.project_id,
    installation_id: scope.repository.installation_id,
    origin_repo_id: scope.repository.repository_id,
    revision: revision,
    commit_sha: commit_sha,
    extractor_version: version,
    deletion_epoch: scoped.deletion_epoch,
    path: path
  }
end

fn load_side(pool :: PoolHandle,
  pin :: Option<DriftFilePin>,
  source_index :: DriftSourceIndex) -> Result<Option<(DriftFilePin, DriftDecodedFile)>, DriftEvidenceStop> do
  case pin do
    None -> Ok(None)
    Some(file) ->
      let indexed = read_pinned_drift_file(pool, file, source_index)?
      Ok(Some((file, indexed)))
  end
end

fn analyze_file(pool :: PoolHandle,
  scoped :: DriftScopedPull,
  service_id :: String,
  file :: MappedFile,
  merge_base :: String,
  head :: DriftFileRevision,
  version :: Int,
  source_index :: DriftSourceIndex,
  registry_lookup :: DriftRegistryLookup) -> Result<List<ReportFinding>, DriftEvidenceStop> do
  let (base_path, head_path) = case file do
    Modified(path) -> (Some(path), Some(path))
    Renamed(previous, current) -> (Some(previous), Some(current))
    Removed(path) -> (Some(path), None)
    Added(path) -> (None, Some(path))
  end
  let base_pin = Option.map(base_path,
    fn path -> file_pin(scoped, MergeBaseFile, merge_base, path, version) end)
  let head_pin = Option.map(head_path,
    fn path -> file_pin(scoped, head, scoped.fence.head.sha, path, version) end)
  let base = load_side(pool, base_pin, source_index)?
  let head_file = load_side(pool, head_pin, source_index)?
  let base_files = case base do
    Some((pin, indexed)) -> Map.from_list([(pin.path, indexed.sites)])
    None -> Map.new()
  end
  let head_files = case head_file do
    Some((pin, indexed)) -> Map.from_list([(pin.path, indexed.sites)])
    None -> Map.new()
  end
  let pairs = Result.map_err(pair_file(file, base_files, head_files, None),
    fn _ -> DriftEvidenceError("drift call sites could not be paired") end)?
  classify_drift_impact(pool,
    pairs,
    Option.map(base, fn((pin, indexed)) -> (pin, indexed.blob_sha) end),
    service_id,
    registry_lookup)
end

fn analyze_scoped(pool :: PoolHandle,
  scoped :: DriftScopedPull,
  version :: Int,
  head :: Option<Int>,
  source_index :: DriftSourceIndex,
  registry_lookup :: DriftRegistryLookup) -> Result<DriftReport, DriftEvidenceStop> do
  if List.length(scoped.services) == 0 do
    return Ok(DriftReport { merge_base_sha: scoped.merge_base_sha, findings: [] })
  end
  let merge_base = Option.ok_or(scoped.merge_base_sha, DriftMergeBaseUnavailable)?
  let head_repo = Option.ok_or(head, DriftHeadRepositoryUnavailable)?
  let revision = if head_repo == scoped.request.repository.repository_id do
    OriginHeadFile
  else
    ForkHeadFile(head_repo)
  end
  let services = for mapped_service in scoped.services do
    let files = for file in mapped_service.files do
      analyze_file(pool,
        scoped,
        mapped_service.service_id,
        file,
        merge_base,
        revision,
        version,
        source_index,
        registry_lookup)?
    end
    List.flatten(files)
  end
  Ok(DriftReport { merge_base_sha: Some(merge_base), findings: List.flatten(services) })
end

fn commit_report(pool :: PoolHandle,
  admission :: DriftReportAdmission,
  observed :: GitHubPullObservation,
  report :: DriftReport) -> DriftAnalyzeOutcome!String do
  case publish_report(pool, admission, observed, report) do
    Ok(publication) -> Ok(DriftAnalyzePublication(publication))
    Err(_) ->
      case read_report_receipt(pool, admission)? do
        Some(receipt) -> Ok(DriftAnalyzePublication(AlreadyPublished(receipt)))
        None -> Err("drift report publication did not return a receipt")
      end
  end
end

## The worker supplies a trusted origin grant and an RLS pool for the same
## deployment as the GitHub governor. Callbacks perform only pinned static reads.
pub fn run_drift_analysis(pool :: PoolHandle,
  database_url :: String,
  attempt :: GithubAttempt,
  request :: AuthorizedDriftPull,
  get :: DriftGithubGet,
  source_index :: DriftSourceIndex) -> DriftAnalyzeOutcome!String do
  let scope = request.scope
  if !Regex.is_match(~r/\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, scope.org_id)
    || scope.project_id <= 0
    || scope.project_id > 4294967295
    || request.extractor_version <= 0
    || request.extractor_version > 2147483647 do
    return Err("invalid authorized drift request")
  end
  let pull = DriftPull {
    repository: scope.repository,
    number: request.pull_number,
    expected_head: request.expected_head
  }
  let snapshot = case read_drift_pull(database_url, attempt, pull, get)? do
    GithubReschedule(at) -> return Ok(DriftAnalyzeReschedule(at))
    GithubComplete(DriftClosed) -> return Ok(DriftAnalyzeClosed)
    GithubComplete(DriftSuperseded) -> return Ok(DriftAnalyzeSuperseded)
    GithubComplete(DriftChanged) -> return Ok(DriftAnalyzeChanged)
    GithubComplete(DriftCurrent(value)) -> value
  end
  let head_repo = snapshot.fence.head.repository_id
  case (request.forks, head_repo) do
    (IgnoreForks, Some(id)) when id != scope.repository.repository_id -> return Ok(DriftAnalyzeForkIgnored)
    (IgnoreForks, None) -> return Ok(DriftAnalyzeUnavailable(DriftHeadRepositoryUnavailable))
    _ -> ()
  end
  let scoped = case read_drift_service_scope(pool, scope, snapshot)? do
    DriftServiceUnverified -> return Ok(DriftAnalyzeUnavailable(DriftAuthorityUnavailable))
    DriftServiceScoped(value) -> value
  end
  let observed = GitHubPullObservation {
    pull: DriftReportPull {
      org_id: scope.org_id,
      project_id: scope.project_id,
      repo_id: snapshot.fence.pull.repository.repository_id,
      pull_number: snapshot.fence.pull.number
    },
    head_sha: snapshot.fence.head.sha,
    base_sha: snapshot.fence.base.sha
  }
  let admission = case begin_report(pool, observed)? do
    Some(value) when value.deletion_epoch == scoped.deletion_epoch -> value
    _ -> return Ok(DriftAnalyzeUnavailable(DriftAuthorityUnavailable))
  end
  let report = case analyze_scoped(pool,
    scoped,
    request.extractor_version,
    head_repo,
    source_index,
    fn pin -> read_drift_registry(pool, pin) end) do
    Ok(value) -> value
    Err(DriftSourceReschedule(at)) -> return Ok(DriftAnalyzeReschedule(at))
    Err(DriftEvidenceError(reason)) -> return Err(reason)
    Err(reason) -> return Ok(DriftAnalyzeUnavailable(reason))
  end
  case recheck_drift_pull(database_url, attempt, snapshot.fence, get)? do
    GithubReschedule(at) -> Ok(DriftAnalyzeReschedule(at))
    GithubComplete(DriftClosed) -> Ok(DriftAnalyzeClosed)
    GithubComplete(DriftSuperseded) -> Ok(DriftAnalyzeSuperseded)
    GithubComplete(DriftChanged) -> Ok(DriftAnalyzeChanged)
    # Success confirms the full fence, so the original observation is identical.
    GithubComplete(DriftCurrent(_)) -> commit_report(pool, admission, observed, report)
  end
end
