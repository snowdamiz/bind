from DashboardRunJobs import DashboardJobAuthority

## The production composition must resolve operator placements and supply scoped
## query and statistics readers, cutoff-aware observations and current planner policy.
pub fn load_dashboard_job_authority() -> DashboardJobAuthority!String do
  Err("dashboard Jobs activation requires a production cutoff-bound observation reader and per-project planner policy")
end
