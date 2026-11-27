from AppProfile import profile_database_url, start_app_profile_runner
from Health import serve_health

fn serve_worker() -> Unit!String do
  let database = if Env.get("BIND_WORKER_ROLE", "") == "trusted" do
    profile_database_url()?
  else
    ""
  end
  if database == "" do
    serve_health("worker", 8084)
    return Ok(())
  end
  Process.install_shutdown_signals()
  let pool = Pool.open(database, 1, 4, 2_000)?
  case start_app_profile_runner(pool) do
    Err(error) ->
      Pool.close(pool)
      Err(error)
    Ok(runner) ->
      serve_health("worker", 8084)
      let _ = Jobs.stop(runner, 1_000)
      let result = Jobs.join(runner)
      Pool.close(pool)
      Result.map(result, fn _ -> () end)
  end
end

fn main() do
  case serve_worker() do
    Ok(_) -> ()
    Err(_) ->
      IO.eprintln("worker: app profile runner unavailable")
      Process.exit(1)
  end
end
