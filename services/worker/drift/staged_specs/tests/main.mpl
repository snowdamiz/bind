from DriftStagedSpecs import (
  StagedSpecScope, StagedIndexSite, StagedReportBasis, StagedSpecReceipt, StagedLandingRequest,
  StageResult, StagedLandingResult, StagedClosureResult, stage_draft, read_landing, observe_closed_unmerged
)

fn at(args :: List<String>, index :: Int) -> String do
  List.get(args, index)
end

fn number(args :: List<String>, index :: Int) -> Int!String do
  Option.ok_or(String.to_int(at(args, index)), "invalid fixture integer")
end

fn show_receipt(status :: String, receipt :: StagedSpecReceipt) -> String do
  "#{status} #{receipt.stage_id} #{receipt.template_id} #{receipt.version}"
end

fn run_fixture(pool :: PoolHandle, args :: List<String>) -> String!String do
  let command = at(args, 1)
  let scope = StagedSpecScope {
    org_id: at(args, 2), project_id: number(args, 3)?, repo_id: number(args, 4)?,
    service_id: at(args, 5), deletion_epoch: number(args, 6)?
  }
  let pin = StagedIndexSite {
    commit_sha: at(args, 7), extractor_version: number(args, 8)?, path: at(args, 9), blob_sha: at(args, 10),
    site_id: U64.parse(at(args, 11))?, skeleton_hash: U64.parse(at(args, 12))?
  }
  if command == "land" do
    let found = read_landing(pool, StagedLandingRequest { scope: scope, landed: pin })?
    return case found do
      LandingUnavailable -> Ok("unavailable")
      LandingAmbiguous -> Ok("ambiguous")
      LandingFound(evidence) ->
        let receipt = evidence.receipt
        let head = receipt.head
        let landed = evidence.landed
        Ok(Json.encode(json {
          id: receipt.stage_id, template: receipt.template_id, version: receipt.version,
          project: receipt.scope.project_id, repo: receipt.scope.repo_id, service_id: receipt.scope.service_id,
          pull: receipt.report.pull_number, report: receipt.report.report_id, base: receipt.report.base_sha,
          epoch: receipt.scope.deletion_epoch, extractor: head.extractor_version, path: head.path,
          head: head.commit_sha, head_blob: head.blob_sha, head_site: U64.to_string(head.site_id),
          landed: landed.commit_sha, landed_blob: landed.blob_sha, landed_site: U64.to_string(landed.site_id),
          hash: U64.to_string(landed.skeleton_hash), line: evidence.landed_line,
          symbol: evidence.landed_symbol, logger: evidence.landed_logger, raw: evidence.draft_json
        }))
    end
  end
  let report = StagedReportBasis {
    org_id: scope.org_id, project_id: scope.project_id, repo_id: scope.repo_id, pull_number: number(args, 13)?,
    head_sha: pin.commit_sha, base_sha: at(args, 14), report_id: number(args, 15)?, deletion_epoch: scope.deletion_epoch
  }
  case command do
    "stage" ->
      ok_stage(stage_draft(pool, scope, report, pin, at(args, 16))?)
    "close" ->
      case observe_closed_unmerged(pool, report, number(args, 16)?)? do
        ClosureRecorded -> Ok("recorded")
        ClosureReplayed -> Ok("replayed")
        ClosureUnavailable -> Ok("unavailable")
        ClosureConflict -> Ok("conflict")
      end
    _ -> Err("unknown fixture command")
  end
end

fn ok_stage(result :: StageResult) -> String!String do
  case result do
    StageStored(receipt) -> Ok(show_receipt("stored", receipt))
    StageReplayed(receipt) -> Ok(show_receipt("replayed", receipt))
    StageUnavailable -> Ok("unavailable")
    StageDraftMismatch -> Ok("draft_mismatch")
    StageCompeting -> Ok("competing")
  end
end

fn run() -> String!String do
  let pool = Pool.open(Env.get("BIND_DRIFT_STAGED_PG", ""), 1, 1, 5000)?
  let result = run_fixture(pool, Env.args())
  Pool.close(pool)
  result
end

fn main() do
  case run() do
    Ok(text) -> println(text)
    Err(reason) ->
      println(reason)
      Process.exit(1)
  end
end
