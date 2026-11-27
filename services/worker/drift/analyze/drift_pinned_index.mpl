from DriftIndexRead import DriftIndexRequest, DriftIndexRead, DriftIndexFile, read_drift_index
from DriftSites import IndexedCallSite, decode_callsites
from GithubAttempt import GithubOutcome

pub type DriftFileRevision do
  MergeBaseFile
  OriginHeadFile
  ForkHeadFile(Int)
end deriving(Eq)

pub struct DriftFilePin do
  org_id :: String
  project_id :: Int
  installation_id :: Int
  origin_repo_id :: Int
  revision :: DriftFileRevision
  commit_sha :: String
  extractor_version :: Int
  deletion_epoch :: Int
  path :: String
end deriving(Eq)

pub struct DriftExtractedFile do
  pin :: DriftFilePin
  blob_sha :: String
  callsites_json :: String
end

## Resolve the exact pin with deterministic extraction. A fork ID describes the
## source identity and grants no installation access. None means unavailable.
pub type DriftSourceIndex = Fun(DriftFilePin) -> GithubOutcome<Option<DriftExtractedFile>>!String

pub type DriftEvidenceStop do
  DriftAuthorityUnavailable
  DriftMergeBaseUnavailable
  DriftHeadRepositoryUnavailable
  DriftPinnedFileUnavailable(DriftFilePin)
  DriftPinnedFileTooLarge(DriftFilePin)
  DriftSourceReschedule(Int)
  DriftEvidenceError(String)
end

pub struct DriftDecodedFile do
  blob_sha :: String
  sites :: List<IndexedCallSite>
end

fn decode_file(blob_sha :: String,
  body :: String,
  pin :: DriftFilePin) -> Result<DriftDecodedFile, DriftEvidenceStop> do
  if Bytes.length(Bytes.from_utf8(body)) > 1048576 do
    return Err(DriftPinnedFileTooLarge(pin))
  end
  let sites = Result.map_err(decode_callsites(body),
    fn _ -> DriftEvidenceError("invalid drift call-site evidence") end)?
  if List.length(sites) > 1024 do
    return Err(DriftPinnedFileTooLarge(pin))
  end
  Ok(DriftDecodedFile { blob_sha: blob_sha, sites: sites })
end

fn extract_pinned(pin :: DriftFilePin,
  source_index :: DriftSourceIndex) -> Result<DriftDecodedFile, DriftEvidenceStop> do
  let result = Result.map_err(source_index(pin),
    fn _ -> DriftEvidenceError("drift source indexing failed") end)?
  case result do
    GithubReschedule(at) -> Err(DriftSourceReschedule(at))
    GithubComplete(None) -> Err(DriftPinnedFileUnavailable(pin))
    GithubComplete(Some(file)) ->
      if file.pin != pin
        || !Regex.is_match(~r/\A[0-9a-f]{40}\z/, file.blob_sha)
        || file.blob_sha == "0000000000000000000000000000000000000000" do
        return Err(DriftEvidenceError("drift source index pin mismatch"))
      end
      decode_file(file.blob_sha, file.callsites_json, pin)
  end
end

pub fn read_pinned_drift_file(pool :: PoolHandle,
  pin :: DriftFilePin,
  source_index :: DriftSourceIndex) -> Result<DriftDecodedFile, DriftEvidenceStop> do
  case pin.revision do
    # Published manifests identify only the linked origin. A fork head needs
    # evidence of that source identity even if the origin has the same SHA.
    ForkHeadFile(_) -> return extract_pinned(pin, source_index)
    _ -> ()
  end
  let request = DriftIndexRequest {
    org_id: pin.org_id,
    project_id: pin.project_id,
    repo_id: pin.origin_repo_id,
    commit_sha: pin.commit_sha,
    extractor_version: pin.extractor_version,
    deletion_epoch: pin.deletion_epoch,
    paths: [pin.path]
  }
  let result = Result.map_err(read_drift_index(pool, request),
    fn _ -> DriftEvidenceError("drift index read failed") end)?
  case result do
    DriftIndexFiles([IndexedDriftPath(file)]) -> decode_file(file.blob_sha,
      Json.encode(file.callsites),
      pin)
    DriftIndexFiles([UnindexedDriftPath(_)]) | DriftIndexManifestMissing -> extract_pinned(pin,
      source_index)
    DriftIndexUnverified -> Err(DriftAuthorityUnavailable)
    DriftIndexTooLarge -> Err(DriftPinnedFileTooLarge(pin))
    _ -> Err(DriftEvidenceError("unexpected drift index path count"))
  end
end
