from AlertEmailService import start_alert_email_service
from AppProfile import profile_database_url, start_app_profile_runner
from CheckoutSweep import start_checkout_sweep
from DashboardRunService import start_dashboard_run_service
from FieldStatsService import start_field_stats_service
from Health import serve_health
from GithubRedeliveryService import start_github_redelivery_service

fn start_app_profiles() -> List<(PoolHandle, Int)>!String do
  let database = profile_database_url()?
  if database == "" do
    return Ok([])
  end
  let pool = Pool.open(database, 1, 4, 2_000)?
  case start_app_profile_runner(pool) do
    Err(error) ->
      Pool.close(pool)
      Err(error)
    Ok(runner) -> Ok([(pool, runner)])
  end
end

fn stop_runners(runners :: List<(PoolHandle, Int)>) -> Unit!String do
  for (_, runner) in runners do
    let _ = Jobs.stop(runner, 1_000)
  end
  let results = for (pool, runner) in runners do
    let result = Jobs.join(runner)
    Pool.close(pool)
    result
  end
  for result in results do
    let _ = result?
  end
  Ok(())
end

fn serve_worker() -> Unit!String do
  let role = Env.get("BIND_WORKER_ROLE", "")
  if role != "trusted" do
    let root = Env.get("BIND_SANDBOX_CHECKOUT_DIR", "")
    if role == "sandbox" && root != "" do
      let sweep = start_checkout_sweep(root)
      serve_health("worker", 8084)
      let _ = Result.map_err(Job.await(sweep), fn _ -> "checkout sweep shutdown failed" end)?
      return Ok(())
    end
    serve_health("worker", 8084)
    return Ok(())
  end
  Process.install_shutdown_signals()
  let profiles = Result.map_err(start_app_profiles(), fn _ -> "app profile runner unavailable" end)?
  case start_field_stats_service() do
    Err(error) ->
      let _ = stop_runners(profiles)
      Err(error)
    Ok(stats) ->
      let runners = profiles ++ stats
      case start_alert_email_service() do
        Err(error) ->
          let _ = stop_runners(runners)
          Err(error)
        Ok(email) ->
          let runners = runners ++ email
          case start_dashboard_run_service() do
            Err(error) ->
              let _ = stop_runners(runners)
              Err(error)
            Ok((dashboard, first_events)) ->
              let runners = runners ++ dashboard
              case start_github_redelivery_service() do
                Err(error) ->
                  let _ = stop_runners(runners)
                  Err(error)
                Ok(redelivery) ->
                  serve_health("worker", 8084)
                  let wake = case first_events do
                    Some(poller) -> Job.await(poller)
                    None -> Ok(())
                  end
                  Result.map_err(stop_runners(runners ++ redelivery),
                    fn _ -> "Jobs runner shutdown failed" end)?
                  Result.map_err(wake, fn _ -> "dashboard first-events wake shutdown failed" end)
              end
          end
      end
  end
end

fn main() do
  case serve_worker() do
    Ok(_) -> ()
    Err(error) ->
      IO.eprintln("worker: #{error}")
      Process.exit(1)
  end
end
