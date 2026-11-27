from RepoCheckout import expire_checkouts

pub fn run_checkout_sweep(root :: String) -> Bool do
  let now_ms = DateTime.to_unix_ms(DateTime.utc_now())
  case expire_checkouts(root, now_ms) do
    Ok(removed) ->
      println("repo.sweep removed #{removed} checkouts")
      true
    Err(error) ->
      IO.eprintln("repo.sweep: #{error}")
      false
  end
end

fn sweep_hourly(root :: String) do
  while !Process.shutdown_requested() do
    let next_sweep = Monotonic.now_nanos() + 3_600_000_000_000
    let _ = run_checkout_sweep(root)
    while !Process.shutdown_requested() && Monotonic.now_nanos() < next_sweep do
      Timer.sleep(1_000)
    end
  end
end

pub fn start_checkout_sweep(root :: String) -> Pid<Unit> do
  Process.install_shutdown_signals()
  Job.async(fn -> sweep_hourly(root) end)
end
