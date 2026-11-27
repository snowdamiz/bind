from ArchetypeInput import ArchetypeInput, AuthorizedEvent, AuthorizedField, FieldKind, FieldSemantic
from CoordinatorInputs import DashboardCoordinatorError, DashboardLoadBasis, DashboardObservations
from DashboardCoordinator import (
  DashboardCoordinator, DashboardPlannerPolicy, DashboardRunProgress, DashboardRunSignal, DashboardRunTarget,
  admit_dashboard_signal, coordinate_dashboard_run
)
from DashboardPublication import DashboardPublicationReceipt
from DashboardRuns import DashboardRunRef, DashboardTrigger, SchemaSignal
from DashboardValidation import DashboardRefreshBudget
from Guard import ContextLimit, GuardPolicy, model_host
from Logs import ClickHouseLogReader
from PatchTypes import ScopeChoices
from QueryExecution import start_query_executor

fn observe(basis :: DashboardLoadBasis) -> DashboardObservations!DashboardCoordinatorError do
  case Env.get("LOAD_ERROR", "") do
    "transient" -> return Err(Retry("fixture source unavailable"))
    "permanent" -> return Err(Permanent("fixture source refused input"))
    _ -> ()
  end
  let cutoff = basis.cutoff_ns / 1000000000
  let events = if Env.get("OBSERVE", "") == "sales" do
    let method = AuthorizedField { id: "fld_Text", name: "method", semantic: FieldSemantic.HttpMethod,
      kind: FieldKind.Text, unit: None, grouping_allowed: true, stats_7d: None }
    [AuthorizedEvent { id: "evt_Sales", name: "Sales", severity: None, fields: [method], actor_link: None,
      account_link: None, events_7d: Some(20000), actor_activity: None }]
  else
    []
  end
  Ok(DashboardObservations {
    archetypes: ArchetypeInput { events: events, actor_history: None, error_records: None, release_volume: [] },
    last_seen_by_event: Map.new(), project_events_7d: Some(20000), project_last_seen: Some(cutoff - 1),
    usage_by_archetype: Map.new(), retirements: Map.new(), scope: ScopeChoices { env: [], services: [], release: [] }
  })
end

fn publication(status :: String, receipt :: DashboardPublicationReceipt) -> Json do
  let revision = Option.unwrap_or(receipt.revision, 0)
  json { status: status, revision: revision, evidence: receipt.evidence }
end

fn run(pool :: PoolHandle) -> Json!String do
  let reference = DashboardRunRef { project_id: Env.get_int("PROJECT", 0), org_id: Env.get("ORG", ""), run_id: Env.get("RUN", "") }
  let command = Env.get("COMMAND", "")
  if command == "admit" do
    let signal = case Env.get("TRIGGER", "") do
      "schema" ->
        let time = DateTime.to_unix_ms(DateTime.utc_now()) * 1000000 - 1801000000000
        Observed(DashboardTrigger.SchemaChange(SchemaSignal.KnownSemantic, time, time, 100))
      "observed" ->
        let time = DateTime.to_unix_ms(DateTime.utc_now()) * 1000000 - 601000000000
        Observed(DashboardTrigger.FirstStructuredEvents(time, 1, 1))
      _ -> FirstEvents
    end
    let status = Result.map_err(admit_dashboard_signal(pool, reference, signal), fn _ -> "admission failure" end)?
    return Ok(json { status: status })
  end
  let endpoint = Env.get("CLICKHOUSE", "")
  let hot = ClickHouseLogReader { endpoint: endpoint, user: "save_dash", password: "" }
  let cold = ClickHouseLogReader { endpoint: endpoint, user: "save_dash_long", password: "" }
  let executor = start_query_executor(hot, Some(cold))?
  let deps = DashboardCoordinator {
    pool: pool, executor: executor, refresh: DashboardRefreshBudget { interval_ms: 30000, query_ms: 20000 },
    profile_repository: fn _ -> Ok(String.to_int(Env.get("REPO", ""))) end,
    statistics_reader: fn(_) do
      let user = Env.get("STATS_USER", "")
      Ok(if user == "" do None else Some(ClickHouseLogReader { endpoint: endpoint, user: user, password: "" }) end)
    end,
    observe: observe,
    planner_policy: fn _ -> Ok(DashboardPlannerPolicy {
      guard: GuardPolicy { model_processing: Env.get("MODEL", "") != "off", target_host: model_host(),
        time_budget_ms: 500, context: Enrich, extra_vendor_prefixes: [] },
      endpoints: ["wafer/us"], reserved_nusd: 100
    }) end
  }
  let through = case command do
    "plan" -> ThroughArrange
    "fill" -> ThroughFill
    _ -> ThroughPublication
  end
  let result = case coordinate_dashboard_run(deps, reference, through) do
    Ok(Checkpointed) -> json { status: "checkpointed" }
    Ok(Published(receipt)) -> publication("committed", receipt)
    Ok(AlreadyPublished(receipt)) -> publication("replayed", receipt)
    Ok(DashboardRunProgress.Unavailable(status)) -> json { status: status }
    Err(Retry(reason)) -> json { status: "retry", reason: reason }
    Err(Permanent(reason)) -> json { status: "permanent", reason: reason }
    Err(Stopped(reason)) -> json { status: "stopped", reason: reason }
  end
  Ok(result)
end

fn execute() -> Json!String do
  let pool = Pool.open(Env.get("DB", ""), 1, 4, 2000)?
  let result = run(pool)
  Pool.close(pool)
  result
end

fn main() do
  case execute() do
    Ok(value) -> println(Json.encode(value))
    Err(reason) -> panic(reason)
  end
end
