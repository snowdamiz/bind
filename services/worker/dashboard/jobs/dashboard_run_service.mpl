from DashboardRunAuthority import load_dashboard_job_authority
from DashboardRunJobs import (
  FirstDashboardWake, dashboard_job_runner_config, handle_dashboard_job, poll_first_dashboard_job,
  poll_user_request_dashboard_job, read_dashboard_job_placements
)

struct WakeState do
  result :: FirstDashboardWake
  next_ns :: Int
end

fn handle_run(context :: String) -> String do
  handle_dashboard_job(context, load_dashboard_job_authority)
end

fn initial_wake() -> WakeState do
  WakeState { result: FirstDashboardPending("", 0), next_ns: 0 }
end

fn wake_project(pool :: PoolHandle, placements :: Map<Int, String>, project :: Int, org :: String,
  prior :: WakeState) -> WakeState do
  if Process.shutdown_requested() || Monotonic.now_nanos() < prior.next_ns do
    return prior
  end
  case prior.result do
    FirstDashboardComplete -> prior
    FirstDashboardPending(checked, _) ->
      let result = case poll_first_dashboard_job(pool, placements, project, org, checked) do
        Ok(status) -> status
        Err(_) ->
          IO.eprintln("worker: dashboard first-events wake failed for project #{project}")
          FirstDashboardPending(checked, 30_000)
      end
      Timer.sleep(50)
      let delay = case result do
        FirstDashboardComplete -> 0
        FirstDashboardPending(_, retry_ms) -> retry_ms
      end
      WakeState { result: result, next_ns: Monotonic.now_nanos() + delay * 1_000_000 }
  end
end

fn poll_dashboard_wakes(pool :: PoolHandle, path :: String, states :: Map<String, WakeState>) do
  if Process.shutdown_requested() do return () end
  let current = case read_dashboard_job_placements(path) do
    Err(_) ->
      IO.eprintln("worker: dashboard Jobs placements unavailable")
      states
    Ok(placements) ->
      let updated = for (project, org) in Map.to_list(placements) do
        let key = "#{org}:#{project}"
        let prior = if Map.has_key(states, key) do Map.get(states, key) else initial_wake() end
        if !Process.shutdown_requested() do
          case poll_user_request_dashboard_job(pool, placements, project, org) do
            Err(_) -> IO.eprintln("worker: dashboard user request handoff failed for project #{project}")
            Ok(_) -> ()
          end
        end
        (key, wake_project(pool, placements, project, org, prior))
      end
      Map.from_list(updated)
  end
  let next_pass = Monotonic.now_nanos() + 5_000_000_000
  while !Process.shutdown_requested() && Monotonic.now_nanos() < next_pass do
    Timer.sleep(100)
  end
  poll_dashboard_wakes(pool, path, current)
end

pub fn start_dashboard_run_service() -> (List<(PoolHandle, Int)>, Option<Pid<Unit>>)!String do
  let path = Env.get("BIND_DASHBOARD_RUNS_PROJECTS_FILE", "")
  if Env.get("BIND_WORKER_ROLE", "") != "trusted" || path == "" do return Ok(([], None)) end
  let authority = load_dashboard_job_authority()?
  let config = dashboard_job_runner_config()?
  let pool = Result.map_err(Pool.open(authority.database_url, 1, 4, 5000),
    fn _ -> "dashboard Jobs database unavailable" end)?
  let runner = authority.validate(pool)
    |> Result.and_then(fn _ do
      Result.map_err(Jobs.start(pool, config, handle_run), fn _ -> "dashboard Jobs runner unavailable" end)
    end)
  case runner do
    Ok(runner) ->
      let poller = Job.async(fn -> poll_dashboard_wakes(pool, path, Map.new()) end)
      Ok(([(pool, runner)], Some(poller)))
    Err(error) ->
      Pool.close(pool)
      Err(error)
  end
end
