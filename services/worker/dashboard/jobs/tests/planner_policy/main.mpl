from ArchetypeCatalog import Archetype, candidate
from CandidatePayload import CandidateQuery, aggregate, array, project_source, tile
from CoordinatorInputs import DashboardCoordinatorError
from DashboardCoordinator import DashboardPlannerPolicy
from DashboardPlanner import PlannerCall, PlanningError, plan_dashboard, restore_dashboard_plan
from DashboardPlannerAuthority import load_dashboard_planner_config, read_dashboard_planner_policy
from DashboardRanking import RankingInput, rank_candidates
from DashboardRunJobs import read_dashboard_job_placements
from DashboardRuns import DashboardRunRef
from Guard import GuardPolicy
from LlmClient import production_endpoint
from LlmMetering import LlmDenial
from LlmTransport import TransportError
from PatchTypes import PlannerInput, ScopeChoices
from RankIdentity import CandidateKey

fn planner_input(run_id :: String) -> PlannerInput do
  let query = json {
    kind: "scalar", source: project_source(), measures: array([aggregate("total", "count")]),
    time: json { range: "30d" }
  }
  let draft = candidate(Archetype.Signups, ["signup"], None, "Signup volume", None,
    CandidateQuery.Executable(query), [tile("number", "up", false)])
  let ranked = rank_candidates([draft], RankingInput {
    now: 1_800_000_000, profile: None, events: [], last_seen_by_event: Map.new(),
    project_events_7d: Some(50_000), project_last_seen: Some(1_799_999_999),
    usage_by_archetype: Map.new(), suppressions: [], visible: []
  })
  PlannerInput { run: run_id, base_revision: None, ranked: ranked, offers: [], pages: [],
    scope: ScopeChoices { env: [], services: [], release: [] } }
end

fn plan(pool :: PoolHandle, run :: DashboardRunRef, placements :: Map<Int, String>) -> Json!String do
  let config = load_dashboard_planner_config()?
  let policy = case read_dashboard_planner_policy(pool, placements, config, run) do
    Err(Stopped(reason)) -> return Ok(json { status: reason })
    Err(Retry(reason)) | Err(Permanent(reason)) -> return Err(reason)
    Ok(value) -> value
  end
  if Env.get("HOLD_POLICY", "") == "1" do
    println("policy captured")
    let _ = IO.read_line()?
    ()
  end
  let input = planner_input(run.run_id)
  let request = PlannerCall { project_id: run.project_id, guard: policy.guard,
    fast_endpoints: policy.endpoints, reserved_nusd: policy.reserved_nusd,
    adds_this_run: 24, new_pages_this_run: 4 }
  let (status, operations) = case plan_dashboard(pool, input, None, request) do
    Err(PlannerOptedOut) ->
      let fallback = restore_dashboard_plan(input, 24, 4, None)?
      ("deterministic", List.length(fallback.ops))
    Err(PlanningTransportFailed(CredentialUnavailable)) -> ("credential_unavailable", 0)
    Ok(planned) ->
      let source = case planned.source do
        ModelPlan -> "model"
        DeterministicPlan(Some(MeteringDenied(ProjectProcessingDisabled))) -> "reservation_denied"
        _ -> return Err("unexpected planner outcome")
      end
      (source, List.length(planned.response.ops))
    _ -> return Err("unexpected planner error")
  end
  Ok(json { status: status, operations: operations, enabled: policy.guard.model_processing,
    endpoints: policy.endpoints, reserved_nusd: policy.reserved_nusd })
end

fn run() -> Json!String do
  let project = Option.ok_or(String.to_int(Env.get("PROJECT", "")), "invalid test project")?
  let ref = DashboardRunRef { project_id: project, org_id: Env.get("ORG", ""), run_id: Env.get("RUN", "") }
  let placements = read_dashboard_job_placements(Env.get("PLACEMENTS", ""))?
  let pool = Pool.open(Env.get("DB", ""), 1, 1, 5000)?
  let result = plan(pool, ref, placements)
  Pool.close(pool)
  result
end

pub fn main() do
  if !String.starts_with(production_endpoint(), "http://127.0.0.1:") do
    panic("dashboard planner policy fixture requires loopback")
  end
  case run() do
    Ok(receipt) -> println(Json.encode(receipt))
    Err(message) -> panic(message)
  end
end
