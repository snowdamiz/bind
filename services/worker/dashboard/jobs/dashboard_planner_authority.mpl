from CoordinatorInputs import DashboardCoordinatorError, scoped
from DashboardCoordinator import DashboardPlannerPolicy
from DashboardRuns import DashboardRunRef
from Guard import ContextLimit, GuardPolicy, model_host

struct PlannerProvider do
  route :: Option<(List<String>, Int)>
end

pub type DashboardPlannerConfig = PlannerProvider

pub fn load_dashboard_planner_config() -> DashboardPlannerConfig!String do
  let mode = Env.get("BIND_DASHBOARD_RUNS_PLANNER_MODE", "")
  let configured_endpoints = Env.get("BIND_DASHBOARD_RUNS_FAST_ENDPOINTS", "")
  let reservation = Env.get("BIND_DASHBOARD_RUNS_RESERVED_NUSD", "")
  case mode do
    "disabled" when configured_endpoints == "" && reservation == "" ->
      return Ok(PlannerProvider { route: None })
    "enabled" -> ()
    _ -> return Err("dashboard planner requires an explicit enabled or disabled provider mode, with route and reservation only in enabled mode")
  end

  # Section 14's approved fast endpoints. Deployment selects a nonempty subset.
  let approved = ["wafer/us", "morph/fp8", "inference-net/us", "particle-ai/us"]
  let endpoints = String.split(configured_endpoints, ",")
  if List.length(endpoints) == 0 ||
    List.any(endpoints, fn slug -> !List.contains(approved, slug) end) ||
    Set.size(Set.from_list(endpoints)) != List.length(endpoints) do
    return Err("dashboard planner requires distinct approved US fast endpoints")
  end
  if !Regex.is_match(~r/\A[0-9]+\z/, reservation) do
    return Err("dashboard planner requires a positive nanoUSD reservation")
  end
  case String.to_int(reservation) do
    Some(amount) when amount > 0 -> Ok(PlannerProvider { route: Some((endpoints, amount)) })
    _ -> Err("dashboard planner requires a positive nanoUSD reservation")
  end
end

fn enabled_for_project(pool :: PoolHandle, run :: DashboardRunRef) -> Bool!DashboardCoordinatorError do
  let rows = Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, run)?
    let role = Pg.query(conn, """
      SELECT current_user = 'bind_worker' AND row_security_active('public.projects'::regclass) AS allowed
      """, [])?
    if Map.get(List.head(role), "allowed") != "t" do return Ok([]) end
    Pg.query(conn, """
      SELECT public.dashboard_planner_processing_enabled($1::bigint) AS enabled
      """, ["#{run.project_id}"])
  end), fn _ -> Retry("dashboard planner policy database unavailable") end)?

  case rows do
    [row] ->
      case Map.get(row, "enabled") do
        "t" -> Ok(true)
        "f" -> Ok(false)
        _ -> Err(Stopped("scope_denied"))
      end
    _ -> Err(Stopped("scope_denied"))
  end
end

## Use the operator placement map and config in the coordinator's planner_policy callback.
pub fn read_dashboard_planner_policy(pool :: PoolHandle, placements :: Map<Int, String>,
  config :: DashboardPlannerConfig, run :: DashboardRunRef) -> DashboardPlannerPolicy!DashboardCoordinatorError do
  if !Map.has_key(placements, run.project_id) || Map.get(placements, run.project_id) != run.org_id do
    return Err(Stopped("scope_denied"))
  end
  let enabled = enabled_for_project(pool, run)?
  let (allow_model, endpoints, reserved_nusd) = case (enabled, config.route) do
    (true, Some((endpoints, amount))) -> (true, endpoints, amount)
    _ -> (false, [], 0)
  end
  Ok(DashboardPlannerPolicy {
    guard: GuardPolicy {
      model_processing: allow_model, target_host: model_host(), context: Enrich,
      time_budget_ms: 5_000, extra_vendor_prefixes: []
    },
    endpoints: endpoints, reserved_nusd: reserved_nusd
  })
end
