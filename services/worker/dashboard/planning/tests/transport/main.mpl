from ArchetypeCatalog import Archetype, candidate
from CandidatePayload import (
  Candidate,
  CandidateQuery,
  aggregate,
  array,
  chart,
  project_source,
  series,
  tile
)
from DashboardPlanner import (
  PlanSource,
  PlannedDashboard,
  PlannerCall,
  PlanningError,
  ScopedPlannerProfile,
  plan_dashboard
)
from DashboardRanking import RankedCandidate, RankingInput, rank_candidates
from Guard import ContextLimit, GuardBlock, GuardPolicy, model_host
from LlmClient import production_endpoint
from LlmMetering import LlmDenial
from LlmReply import ReplyError, ReplyFailure, RetryDisposition
from LlmTransport import TransportError
from PatchTypes import (
  CurrentPageSpec,
  PageRef,
  PatchOperation,
  PlannerCandidate,
  PlannerInput,
  PlannerResponse,
  ScopeChoices,
  SectionRef
)
from ProfileOutput import ProfileOutput
from RankIdentity import CandidateKey

fn shortlist() -> List<RankedCandidate> do
  let source = project_source()
  let measure = aggregate("total", "count")
  let trend = series(source, [measure], [], "30d", "1d", false)
  let scalar = json {
    kind: "scalar",
    source: source,
    measures: array([measure]),
    time: json { range: "30d" }
  }
  let archetypes = [
    Archetype.RevenueOverTime,
    Archetype.Signups,
    Archetype.ActiveUsers,
    Archetype.ActiveAccounts,
    Archetype.ErrorRate
  ]
  let drafts = List.flatten(for kind in archetypes do
    for n in 1..9 do
      let (query, view) = if n <= 5 do
        (scalar, tile("number", "up", false))
      else
        (trend, chart("line", "number", false))
      end
      candidate(kind,
        ["private-catalog-id-#{n}"],
        None,
        "private-evidence-fixture",
        None,
        CandidateQuery.Executable(query),
        [view])
    end
  end)
  let now = 1_800_000_000
  rank_candidates(drafts,
    RankingInput {
      now: now,
      profile: None,
      events: [],
      last_seen_by_event: Map.new(),
      project_events_7d: Some(50_000),
      project_last_seen: Some(now - 1),
      usage_by_archetype: Map.new(),
      suppressions: [],
      visible: []
    })
end

fn operation(op :: PatchOperation) -> Json do
  case op do
    AddPage(AddedPage(ref), title, _, _) -> json { op: "page", id: ref, title: title }
    AddSection(AddedPage(page), AddedSection(ref), title, _) ->
      json { op: "section", page: page, id: ref, title: title }
    AddItem(AddedSection(section), candidate, copy, _) ->
      json {
        op: "item",
        section: section,
        id: candidate.id,
        title: copy.title,
        primitive: candidate.primitive
      }
    _ -> panic("unexpected operation in planner transport fixture")
  end
end

fn source_name(source :: PlanSource) -> String do
  case source do
    ModelPlan -> "model"
    DeterministicPlan(None) -> "empty"
    DeterministicPlan(Some(ProviderFailed(reply))) ->
      case (reply.failure, reply.retry) do
        (InvalidContent, DoNotRetry) -> "invalid-content"
        (HttpStatus(429), RetryAfterSeconds(30)) -> "rate-limited"
        _ -> panic("unexpected provider failure")
      end
    DeterministicPlan(Some(MeteringDenied(PurposeBudget))) -> "purpose-budget"
    _ -> panic("unexpected fallback reason")
  end
end

fn result(value :: PlannedDashboard!PlanningError) -> Json do
  case value do
    Ok(plan) ->
      let response = plan.response
      if List.length(response.dropped) != 0 do
        panic("unexpected dropped operation")
      end
      json {
        source: source_name(plan.source),
        run: response.run,
        base_revision: response.base_revision,
        ops: array(List.map(response.ops, operation))
      }
    Err(PlannerOptedOut) -> json { error: "opted-out" }
    Err(InvalidPlanningInput("profile belongs to another project")) -> json {
      error: "profile-scope"
    }
    Err(PlanningTransportFailed(GuardBlocked(InvalidTarget))) -> json { error: "guard-blocked" }
    Err(PlanningTransportFailed(DuplicateAttempt)) -> json { error: "duplicate-attempt" }
    Err(InvalidPlanningInput(reason)) -> panic(reason)
    Err(PlanningTransportFailed(GuardBlocked(InvalidRequest))) -> json { error: "guard-invalid" }
    _ -> panic("unexpected planning error")
  end
end

fn run(mode :: String, run_id :: String) -> Json!String do
  let populated = mode == "existing"
  let input = PlannerInput {
    run: run_id,
    base_revision: if populated do
      Some("revision-a")
    else
      None
    end,
    ranked: if mode == "empty" do
      []
    else
      shortlist()
    end,
    offers: [],
    pages: if populated do
      [CurrentPageSpec { id: "page-a", sections: [] }]
    else
      []
    end,
    scope: ScopeChoices {
      env: if mode == "unsafe-id" do
        ["123456789012"]
      else
        ["production"]
      end,
      services: ["checkout"],
      release: []
    }
  }
  let profile = ScopedPlannerProfile {
    project_id: if mode == "wrong-profile" do
      2
    else
      1
    end,
    profile: ProfileOutput {
      summary: "Checkout for stores. fixture@example.test",
      app_kind: "ecommerce",
      business_model: "transactional",
      primary_entities: ["order"]
    }
  }
  let guard = GuardPolicy {
    model_processing: mode != "opted-out",
    target_host: if mode == "blocked" do
      "fixture.invalid"
    else
      model_host()
    end,
    context: Enrich,
    time_budget_ms: 5_000,
    extra_vendor_prefixes: []
  }
  let config = PlannerCall {
    project_id: 1,
    guard: guard,
    fast_endpoints: ["wafer/us"],
    reserved_nusd: 100,
    adds_this_run: if mode == "tight" do
      3
    else
      100
    end,
    new_pages_this_run: if mode == "tight" do
      1
    else
      100
    end
  }
  let pool = Pool.open(Env.get("BIND_PLANNER_TEST_DB", ""), 1, 1, 10_000)?
  let planned = plan_dashboard(pool, input, Some(profile), config)
  Pool.close(pool)
  Ok(result(planned))
end

pub fn main() do
  if !String.starts_with(production_endpoint(), "http://127.0.0.1:") do
    panic("planner fixture requires loopback")
  end
  let args = Env.args()
  case run(List.get(args, 1), List.get(args, 2)) do
    Ok(response) -> println(Json.encode(response))
    Err(error) -> panic(error)
  end
end
