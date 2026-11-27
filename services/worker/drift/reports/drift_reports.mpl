from DriftAnalysis import Finding, finding_kind_name, finding_level_name
from DriftReferences import ReferenceUsers

pub struct DriftReportPull do
  org_id :: String
  project_id :: Int
  repo_id :: Int
  pull_number :: Int
end deriving(Eq)

pub struct GitHubPullObservation do
  pull :: DriftReportPull
  head_sha :: String
  base_sha :: String
end deriving(Eq)

pub struct DriftReportAdmission do
  observed :: GitHubPullObservation
  attempt_id :: String
  deletion_epoch :: Int
end

pub struct DriftReportReceipt do
  observed :: GitHubPullObservation
  report_id :: Int
  deletion_epoch :: Int
end

pub struct ReportFinding do
  finding :: Finding
  affected :: Option<ReferenceUsers>
end

pub struct DriftReport do
  merge_base_sha :: Option<String>
  findings :: List<ReportFinding>
end

pub type DriftReportPublication do
  Published(DriftReportReceipt)
  AlreadyPublished(DriftReportReceipt)
  PullChanged
  Superseded
  AuthorityChanged
end

fn git_sha(value :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{40}\z/, value)
end

fn uuid(value :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, value)
end

fn validate_observation(observed :: GitHubPullObservation) -> Unit!String do
  let pull = observed.pull
  if !uuid(pull.org_id) || pull.project_id <= 0 || pull.project_id > 4294967295
    || pull.repo_id <= 0 || pull.pull_number <= 0
    || !git_sha(observed.head_sha) || !git_sha(observed.base_sha) do
    return Err("invalid drift pull observation")
  end
  Ok(())
end

fn scoped_query(pool :: PoolHandle, pull :: DriftReportPull,
  sql :: String, trailing :: List<String>) -> List<Map<String, String>>!String do
  let project = "#{pull.project_id}"
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '3000ms'", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [pull.org_id, project])?
      Pg.query(conn, sql, [project, "#{pull.repo_id}", "#{pull.pull_number}"] ++ trailing)
    end)
end

fn receipt(observed :: GitHubPullObservation, epoch :: Int, id :: String) -> DriftReportReceipt!String do
  case String.to_int(id) do
    Some(value) when value > 0 ->
      Ok(DriftReportReceipt { observed: observed, report_id: value, deletion_epoch: epoch })
    _ -> Err("invalid drift report receipt")
  end
end

fn optional_id(value :: Option<U64>) -> String do
  case value do
    Some(id) -> Json.encode_string(U64.to_string(id))
    None -> "null"
  end
end

fn optional_string(value :: Option<String>) -> String do
  case value do
    Some(text) -> Json.encode_string(text)
    None -> "null"
  end
end

fn optional_hole(value :: Option<Int>) -> String do
  case value do
    Some(hole) -> "#{hole}"
    None -> "null"
  end
end

fn encode_finding(entry :: ReportFinding) -> String do
  let fact = entry.finding
  let (template, event, field) = case fact.registry do
    Some(target) ->
      (optional_id(Some(target.template_id)), Json.encode_string(target.event_type_id), optional_string(target.field_id))
    None -> ("null", "null", "null")
  end
  let (items, alerts) = case entry.affected do
    Some(users) -> (Json.encode(users.item_ids), Json.encode(users.alert_rule_ids))
    None -> ("null", "null")
  end
  """
  {"kind":"#{finding_kind_name(fact.kind)}","level":"#{finding_level_name(fact.level)}",
   "base_site_id":#{optional_id(fact.base_site_id)},"head_site_id":#{optional_id(fact.head_site_id)},
   "base_hole":#{optional_hole(fact.base_hole)},"head_hole":#{optional_hole(fact.head_hole)},
   "template_id":#{template},"event_type_id":#{event},"field_id":#{field},"pii_class":#{optional_string(fact.pii_class)},
   "item_ids":#{items},"alert_rule_ids":#{alerts}}
  """
end

## Call with the current pull returned by GitHub before analyzing the pinned revisions.
pub fn begin_report(pool :: PoolHandle, observed :: GitHubPullObservation) -> Option<DriftReportAdmission>!String do
  validate_observation(observed)?
  let rows = scoped_query(pool, observed.pull, """
    SELECT attempt_id, deletion_epoch FROM public.drift_report_begin(
      $1::bigint, $2::bigint, $3::bigint, $4::public.repo_git_sha, $5::public.repo_git_sha)
    """, [observed.head_sha, observed.base_sha])?
  case rows do
    [] -> Ok(None)
    [row] ->
      let attempt_id = Map.get(row, "attempt_id")
      case String.to_int(Map.get(row, "deletion_epoch")) do
        Some(epoch) when epoch >= 0 && uuid(attempt_id) ->
          Ok(Some(DriftReportAdmission { observed: observed, attempt_id: attempt_id, deletion_epoch: epoch }))
        _ -> Err("invalid drift report admission")
      end
    _ -> Err("invalid drift report admission count")
  end
end

## Current must come from a fresh, authoritative GitHub pull read after analysis.
pub fn publish_report(pool :: PoolHandle, admission :: DriftReportAdmission,
  current :: GitHubPullObservation, report :: DriftReport) -> DriftReportPublication!String do
  if current != admission.observed do
    return Ok(PullChanged)
  end
  validate_observation(current)?
  if !uuid(admission.attempt_id) || admission.deletion_epoch < 0 do
    return Err("invalid drift report admission")
  end
  let merge_base = case report.merge_base_sha do
    Some(sha) when git_sha(sha) -> sha
    None when List.length(report.findings) == 0 -> ""
    _ -> return Err("invalid drift report merge base")
  end
  let facts = "[#{String.join(List.map(report.findings, encode_finding), ",")}]"
  let rows = scoped_query(pool, current.pull, """
    SELECT outcome, report_id FROM public.drift_report_publish(
      $1::bigint, $2::bigint, $3::bigint, $4::uuid, $5::bigint, $6::public.repo_git_sha,
      $7::public.repo_git_sha, nullif($8, '')::public.repo_git_sha, $9::jsonb)
    """, [admission.attempt_id, "#{admission.deletion_epoch}", current.head_sha, current.base_sha, merge_base, facts])?
  case rows do
    [row] ->
      let id = Map.get(row, "report_id")
      case Map.get(row, "outcome") do
        "published" -> Ok(Published(receipt(current, admission.deletion_epoch, id)?))
        "already_published" -> Ok(AlreadyPublished(receipt(current, admission.deletion_epoch, id)?))
        "pull_changed" -> Ok(PullChanged)
        "superseded" -> Ok(Superseded)
        "authority_changed" -> Ok(AuthorityChanged)
        _ -> Err("invalid drift report publication")
      end
    _ -> Err("invalid drift report publication count")
  end
end

## Recover an acknowledgement for a published basis while its authority is active.
pub fn read_report_receipt(pool :: PoolHandle, admission :: DriftReportAdmission) -> Option<DriftReportReceipt>!String do
  let observed = admission.observed
  validate_observation(observed)?
  if admission.deletion_epoch < 0 do
    return Err("invalid drift report deletion epoch")
  end
  let rows = scoped_query(pool, observed.pull, """
    SELECT public.drift_report_receipt(
      $1::bigint, $2::bigint, $3::bigint, $4::public.repo_git_sha, $5::public.repo_git_sha, $6::bigint) AS report_id
    """, [observed.head_sha, observed.base_sha, "#{admission.deletion_epoch}"])?
  case rows do
    [row] ->
      let id = Map.get(row, "report_id")
      if id == "" do
        Ok(None)
      else
        Ok(Some(receipt(observed, admission.deletion_epoch, id)?))
      end
    _ -> Err("invalid drift report receipt count")
  end
end
