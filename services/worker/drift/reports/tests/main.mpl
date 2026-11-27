from DriftAnalysis import (FieldReference, RegistryImpact, classify_file, empty_reference_facts)
from DriftPairing import MappedFile, pair_file
from DriftReferences import ReferenceUsers
from DriftSites import decode_callsites
from DriftReports import (
  DriftReportPull,
  DriftReport,
  DriftReportAdmission,
  DriftReportPublication,
  GitHubPullObservation,
  ReportFinding,
  begin_report,
  publish_report,
  read_report_receipt
)

fn number(text :: String) -> Int!String do
  Option.ok_or(String.to_int(text), "invalid fixture number")
end

fn report(variant :: String) -> DriftReport!String do
  if variant == "empty" do
    return Ok(DriftReport { merge_base_sha: None, findings: [] })
  end
  let base = decode_callsites("""
    [{"site_id":"18446744073709551615","skeleton_hash":"90","line":4,"end_line":4,"column":3,
      "symbol":"Checkout.complete","level":9,
      "skeleton":[{"lit":"checkout fixture-source-marker paid ref="},{"hole":0},{"lit":" amount="},{"hole":1}],
      "holes":[{"n":0,"expr":"order.id"},{"n":1,"expr":"order.fixtureSecret"}]}]
    """)?
  let head = decode_callsites("""
    [{"site_id":"18446744073709551614","skeleton_hash":"91","line":5,"end_line":5,"column":3,
      "symbol":"Checkout.complete","level":13,
      "skeleton":[{"lit":"checkout fixture-source-marker paid ref="},{"hole":0}],
      "holes":[{"n":0,"expr":"order.id"}]}]
    """)?
  let file = pair_file(MappedFile.Modified("fixture-source.ts"),
    %{"fixture-source.ts" => base}, %{"fixture-source.ts" => head}, None)?
  let input = empty_reference_facts()
  let site = List.head(base)
  let target = RegistryImpact {
    template_id: U64.parse("1")?,
    event_type_id: "evt_Paid",
    last_template: true,
    event_referenced: true,
    severity_alert: true,
    fields: %{1 => FieldReference { field_id: "fld_Price", referenced: true }}
  }
  let facts = if variant == "unknown" do
    input
  else
    %{input | base_registry: %{site.site_id => target}}
  end
  let findings = for finding in classify_file(file, facts) do
    let affected = case finding.registry do
      Some(_) when variant == "refs-unknown" -> None
      Some(registry) when registry.field_id == Some("fld_Price") ->
        let item_id = if variant == "invalid" do "fixture-secret-marker" else "itm_Price" end
        Some(ReferenceUsers { item_ids: [item_id], alert_rule_ids: ["alr_Price"] })
      Some(_) -> Some(ReferenceUsers { item_ids: [], alert_rule_ids: [] })
      None -> None
    end
    ReportFinding { finding: finding, affected: affected }
  end
  Ok(DriftReport { merge_base_sha: Some("dddddddddddddddddddddddddddddddddddddddd"), findings: findings })
end

fn run(pool :: PoolHandle, args :: List<String>) -> String!String do
  let operation = List.get(args, 0)
  let scope = DriftReportPull {
    project_id: number(List.get(args, 1))?,
    org_id: List.get(args, 2),
    repo_id: number(List.get(args, 3))?,
    pull_number: number(List.get(args, 4))?
  }
  let observed = GitHubPullObservation {
    pull: scope,
    head_sha: List.get(args, 5),
    base_sha: List.get(args, 6)
  }
  if operation == "begin" do
    let value = begin_report(pool, observed)?
    return Ok(case value do
      Some(admission) -> "#{admission.attempt_id} #{admission.deletion_epoch}"
      None -> "unavailable"
    end)
  end
  let admission = DriftReportAdmission {
    observed: observed,
    attempt_id: List.get(args, 7),
    deletion_epoch: number(List.get(args, 8))?
  }
  if operation == "receipt" do
    return Ok(case read_report_receipt(pool, admission)? do
      Some(receipt) -> "receipt #{receipt.report_id}"
      None -> "missing"
    end)
  end
  let current = GitHubPullObservation {
    pull: %{scope | repo_id: number(List.get(args, 9))?, pull_number: number(List.get(args, 10))?},
    head_sha: List.get(args, 11),
    base_sha: List.get(args, 12)
  }
  let payload = report(List.get(args, 13))?
  let publication = publish_report(pool, admission, current, payload)?
  Ok(case publication do
    Published(receipt) -> "published #{receipt.report_id}"
    AlreadyPublished(receipt) -> "already_published #{receipt.report_id}"
    PullChanged -> "pull_changed"
    Superseded -> "superseded"
    AuthorityChanged -> "authority_changed"
  end)
end

fn fixture() -> String!String do
  let pool = Pool.open(Env.get("BIND_DRIFT_REPORT_GATE_PG", ""), 1, 1, 5000)?
  let outcome = run(pool, List.drop(Env.args(), 1))
  Pool.close(pool)
  outcome
end

fn main() do
  case fixture() do
    Ok(value) -> println(value)
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
