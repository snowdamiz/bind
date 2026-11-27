from RepoCheckout import expire_checkouts

fn run_sweep(root :: String) -> Bool do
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

fn hourly(root :: String) -> Unit do
  let start_ns = Monotonic.now_nanos()
  let _ = run_sweep(root)
  let remaining_ns = 3600000000000 - (Monotonic.now_nanos() - start_ns)
  if remaining_ns > 0 do
    Timer.sleep((remaining_ns + 999999) / 1000000)
  end
  hourly(root)
end

fn main() do
  case Env.args() do
    [_, "--hourly", root] -> hourly(root)
    [_, root] ->
      if !run_sweep(root) do
        Process.exit(1)
      end
    _ ->
      IO.eprintln("Usage: repo-sweep [--hourly] /absolute/path/to/checkouts")
      Process.exit(2)
  end
end
