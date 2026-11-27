from DashboardRunAuthority import load_dashboard_job_authority
from DashboardRunJobs import dashboard_job_runner_config, handle_dashboard_job

fn handle_run(context :: String) -> String do
  handle_dashboard_job(context, load_dashboard_job_authority)
end

pub fn start_dashboard_run_service() -> List<(PoolHandle, Int)>!String do
  if Env.get("BIND_WORKER_ROLE", "") != "trusted" ||
    Env.get("BIND_DASHBOARD_RUNS_PROJECTS_FILE", "") == "" do
    return Ok([])
  end
  let authority = load_dashboard_job_authority()?
  let config = dashboard_job_runner_config()?
  let pool = Result.map_err(Pool.open(authority.database_url, 1, 4, 5000),
    fn _ -> "dashboard Jobs database unavailable" end)?
  case Jobs.start(pool, config, handle_run) do
    Ok(runner) -> Ok([(pool, runner)])
    Err(_) ->
      Pool.close(pool)
      Err("dashboard Jobs runner unavailable")
  end
end
