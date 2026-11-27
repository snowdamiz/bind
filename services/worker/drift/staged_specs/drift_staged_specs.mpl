from ParserDraft import ParserDraft, read_draft
from PathGlobs import valid_repo_path
from ServicePaths import ServiceMapping, ServiceScope, compile_scope, path_in_scope

pub struct StagedSpecScope do
  org_id :: String
  project_id :: Int
  repo_id :: Int
  service_id :: String
  deletion_epoch :: Int
end deriving(Eq)

pub struct StagedIndexSite do
  commit_sha :: String
  extractor_version :: Int
  path :: String
  blob_sha :: String
  site_id :: U64
  skeleton_hash :: U64
end deriving(Eq)

pub struct StagedReportBasis do
  org_id :: String
  project_id :: Int
  repo_id :: Int
  pull_number :: Int
  head_sha :: String
  base_sha :: String
  report_id :: Int
  deletion_epoch :: Int
end deriving(Eq)

pub struct StagedSpecReceipt do
  stage_id :: Int
  scope :: StagedSpecScope
  report :: StagedReportBasis
  head :: StagedIndexSite
  template_id :: String
  version :: Int
end deriving(Eq)

pub type StageResult do
  StageStored(StagedSpecReceipt)
  StageReplayed(StagedSpecReceipt)
  StageUnavailable
  StageDraftMismatch
  StageCompeting
end

pub struct StagedLandingRequest do
  scope :: StagedSpecScope
  landed :: StagedIndexSite
end

pub struct StagedLandingEvidence do
  receipt :: StagedSpecReceipt
  landed :: StagedIndexSite
  landed_line :: Int
  landed_symbol :: String
  landed_logger :: String
  draft_json :: String
end deriving(Eq)

pub type StagedLandingResult do
  LandingFound(StagedLandingEvidence)
  LandingUnavailable
  LandingAmbiguous
end

pub type StagedClosureResult do
  ClosureRecorded
  ClosureReplayed
  ClosureUnavailable
  ClosureConflict
end

fn valid_sha(sha :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha) && sha != "0000000000000000000000000000000000000000"
end

fn validate_authority(org :: String, project :: Int, repo :: Int, epoch :: Int) -> Unit!String do
  if !Regex.is_match(~r/\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, org)
    || project <= 0 || project > 4294967295 || repo <= 0 || epoch < 0 do
    return Err("invalid staged parser authority")
  end
  Ok(())
end

fn validate_report(report :: StagedReportBasis) -> Unit!String do
  validate_authority(report.org_id, report.project_id, report.repo_id, report.deletion_epoch)?
  if report.report_id <= 0 || report.pull_number <= 0
    || !valid_sha(report.head_sha) || !valid_sha(report.base_sha) do
    return Err("invalid staged parser report receipt")
  end
  Ok(())
end

fn validate_site_request(scope :: StagedSpecScope, site :: StagedIndexSite) -> Unit!String do
  validate_authority(scope.org_id, scope.project_id, scope.repo_id, scope.deletion_epoch)?
  if String.trim(scope.service_id) == "" || String.length(scope.service_id) > 1024
    || String.contains(scope.service_id, "\0")
    || !valid_repo_path(site.path) || Bytes.length(Bytes.from_utf8(site.path)) > 4096
    || !valid_sha(site.commit_sha) || !valid_sha(site.blob_sha)
    || site.extractor_version <= 0 || site.extractor_version > 2147483647 do
    return Err("invalid staged parser site request")
  end
  Ok(())
end

fn read_bounded_draft(raw :: String) -> ParserDraft!String do
  if raw == "" || Bytes.length(Bytes.from_utf8(raw)) > 65536 do
    return Err("staged parser draft exceeds byte limit")
  end
  let draft = Result.map_err(read_draft(raw), fn _ -> "invalid staged parser draft" end)?
  if List.length(draft.tests) > 64 do
    return Err("staged parser draft exceeds test limit")
  end
  Ok(draft)
end

fn set_scope(conn :: borrow PgConn, org :: String, project :: Int) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [org, "#{project}"])?
  Ok(())
end

fn strings(value :: Json) -> List<String>!String do
  let items = for index in 0..Json.array_length(value)? do
    Json.as_string(Json.array_get(value, index)?)?
  end
  Ok(items)
end

fn scope_params(scope :: StagedSpecScope) -> List<String> do
  ["#{scope.project_id}", "#{scope.repo_id}", "#{scope.deletion_epoch}", scope.service_id]
end

fn lock_mapping(conn :: borrow PgConn, scope :: StagedSpecScope) -> Option<ServiceScope>!String do
  let rows = Pg.query(conn,
    "SELECT mapping::text FROM public.drift_staged_scope($1::bigint, $2::bigint, $3::bigint, $4)",
    scope_params(scope))?
  case rows do
    [] -> Ok(None)
    [row] ->
      let mapping = Json.parse(Map.get(row, "mapping"))?
      let applied = ServiceMapping {
        service_id: scope.service_id,
        include_globs: strings(Json.object_get(mapping, "include")?)?,
        exclude_globs: strings(Json.object_get(mapping, "exclude")?)?
      }
      Ok(Some(compile_scope(Some(applied))?))
    _ -> Err("invalid staged parser service mapping")
  end
end

fn new_receipt(id :: Int, scope :: StagedSpecScope, report :: StagedReportBasis, head :: StagedIndexSite,
  draft :: ParserDraft) -> StagedSpecReceipt do
  StagedSpecReceipt {
    stage_id: id, scope: scope, report: report, head: head,
    template_id: draft.template_id, version: draft.version
  }
end

fn site_params(site :: StagedIndexSite) -> List<String> do
  ["#{site.extractor_version}", site.path, site.blob_sha,
    U64.to_string(site.site_id), U64.to_string(site.skeleton_hash)]
end

fn positive_id(value :: String) -> Int!String do
  case String.to_int(value) do
    Some(id) when id > 0 -> Ok(id)
    _ -> Err("invalid staged parser receipt identity")
  end
end

## Supply the selected report receipt, a freshly authorized head pin, and raw agent draft JSON.
pub fn stage_draft(pool :: PoolHandle, scope :: StagedSpecScope, report :: StagedReportBasis,
  head :: StagedIndexSite, raw :: String) -> StageResult!String do
  validate_site_request(scope, head)?
  validate_report(report)?
  if report.org_id != scope.org_id || report.project_id != scope.project_id || report.repo_id != scope.repo_id
    || report.deletion_epoch != scope.deletion_epoch || report.head_sha != head.commit_sha do
    return Ok(StageUnavailable)
  end
  let draft = read_bounded_draft(raw)?
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '3000ms'", [])?
    set_scope(conn, scope.org_id, scope.project_id)?
    case lock_mapping(conn, scope)? do
      Some(mapping) when path_in_scope(mapping, head.path) -> ()
      _ -> return Ok(StageUnavailable)
    end
    let rows = Result.map_err(Pg.query(conn, """
      SELECT outcome, receipt_id FROM public.drift_stage_spec($1::bigint, $2::bigint, $3::bigint, $4,
        $5::bigint, $6::bigint, $7::public.repo_git_sha, $8::public.repo_git_sha, $9::integer,
        $10::public.repo_relative_path, $11::public.repo_git_sha, $12::public.callsite_uint64,
        $13::public.callsite_uint64, $14)
      """, scope_params(scope) ++ ["#{report.pull_number}", "#{report.report_id}", report.head_sha, report.base_sha]
        ++ site_params(head) ++ [raw]), fn _ -> "staged parser write failed" end)?
    case rows do
      [row] ->
        case Map.get(row, "outcome") do
          "unavailable" -> Ok(StageUnavailable)
          "draft_mismatch" -> Ok(StageDraftMismatch)
          "competing" -> Ok(StageCompeting)
          "stored" -> Ok(StageStored(new_receipt(positive_id(Map.get(row, "receipt_id"))?, scope, report, head, draft)))
          "replayed" -> Ok(StageReplayed(new_receipt(positive_id(Map.get(row, "receipt_id"))?, scope, report, head, draft)))
          _ -> Err("invalid staged parser write outcome")
        end
      _ -> Err("invalid staged parser write response")
    end
  end)
end

fn string_member(value :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(value, key)?)
end

fn landing_evidence(request :: StagedLandingRequest, row :: Map<String, String>) -> StagedLandingEvidence!String do
  let scope = request.scope
  let landed = request.landed
  let basis = Json.parse(Map.get(row, "basis"))?
  let raw = Map.get(row, "draft_source")
  let draft = read_bounded_draft(raw)?
  let report = StagedReportBasis {
    org_id: scope.org_id, project_id: scope.project_id, repo_id: scope.repo_id,
    pull_number: positive_id(string_member(basis, "pull")?)?,
    head_sha: string_member(basis, "head")?, base_sha: string_member(basis, "base")?,
    report_id: positive_id(string_member(basis, "report")?)?,
    deletion_epoch: scope.deletion_epoch
  }
  let head = StagedIndexSite {
    commit_sha: report.head_sha, extractor_version: landed.extractor_version, path: landed.path,
    blob_sha: string_member(basis, "head_blob")?,
    site_id: U64.parse(string_member(basis, "head_site")?)?, skeleton_hash: landed.skeleton_hash
  }
  let receipt = new_receipt(positive_id(string_member(basis, "receipt")?)?, scope, report, head, draft)
  Ok(StagedLandingEvidence {
    receipt: receipt, landed: landed, landed_line: Json.as_int(Json.object_get(basis, "line")?)?,
    landed_symbol: string_member(basis, "symbol")?, landed_logger: string_member(basis, "logger")?, draft_json: raw
  })
end

## Use a READ COMMITTED transaction to retain the authority locks through an adjoining write.
## The caller supplies an authenticated tracked-branch commit and its exact published site.
pub fn read_landing_in_transaction(conn :: borrow PgConn, request :: StagedLandingRequest) -> StagedLandingResult!String do
  let scope = request.scope
  let landed = request.landed
  validate_site_request(scope, landed)?
  set_scope(conn, scope.org_id, scope.project_id)?
  let mapping = case lock_mapping(conn, scope)? do
    Some(applied) when path_in_scope(applied, landed.path) -> applied
    _ -> return Ok(LandingUnavailable)
  end
  let rows = Pg.query(conn, """
    SELECT outcome, basis::text, draft_source, other_paths::text
    FROM public.drift_staged_landing($1::bigint, $2::bigint, $3::bigint, $4, $5::public.repo_git_sha,
      $6::integer, $7::public.repo_relative_path, $8::public.repo_git_sha,
      $9::public.callsite_uint64, $10::public.callsite_uint64)
    """, scope_params(scope) ++ [landed.commit_sha] ++ site_params(landed))?
  case rows do
    [row] ->
      case Map.get(row, "outcome") do
        "unavailable" -> Ok(LandingUnavailable)
        "ambiguous" -> Ok(LandingAmbiguous)
        "found" ->
          let other_paths = strings(Json.parse(Map.get(row, "other_paths"))?)?
          if List.length(other_paths) > 128 || List.any(other_paths, fn path -> path_in_scope(mapping, path) end) do
            Ok(LandingAmbiguous)
          else
            Ok(LandingFound(landing_evidence(request, row)?))
          end
        _ -> Err("invalid staged parser landing outcome")
      end
    _ -> Err("invalid staged parser landing response")
  end
end

pub fn read_landing(pool :: PoolHandle, request :: StagedLandingRequest) -> StagedLandingResult!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '3000ms'", [])?
    read_landing_in_transaction(conn, request)
  end)
end

## The caller must verify that this exact pull was closed without a merge and supply its GitHub close time.
pub fn observe_closed_unmerged(pool :: PoolHandle, report :: StagedReportBasis,
  closed_at_unix :: Int) -> StagedClosureResult!String do
  validate_report(report)?
  if closed_at_unix <= 0 do
    return Err("invalid closed-unmerged timestamp")
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '3000ms'", [])?
    set_scope(conn, report.org_id, report.project_id)?
    let rows = Pg.query(conn, """
      SELECT public.drift_staged_close($1::bigint, $2::bigint, $3::bigint, $4::bigint, $5::bigint,
        $6::public.repo_git_sha, $7::public.repo_git_sha, $8::bigint) AS outcome
      """, ["#{report.project_id}", "#{report.repo_id}", "#{report.deletion_epoch}", "#{report.pull_number}",
            "#{report.report_id}", report.head_sha, report.base_sha, "#{closed_at_unix}"])?
    case rows do
      [row] ->
        case Map.get(row, "outcome") do
          "recorded" -> Ok(ClosureRecorded)
          "replayed" -> Ok(ClosureReplayed)
          "unavailable" -> Ok(ClosureUnavailable)
          "conflict" -> Ok(ClosureConflict)
          _ -> Err("invalid staged parser closure outcome")
        end
      _ -> Err("invalid staged parser closure response")
    end
  end)
end
