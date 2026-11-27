from CheckoutSweep import run_checkout_sweep, start_checkout_sweep

fn main() do
  case Env.args() do
    [_, "--hourly", root] ->
      let sweep = start_checkout_sweep(root)
      case Job.await(sweep) do
        Ok(_) -> ()
        Err(_) ->
          IO.eprintln("repo.sweep: hourly task failed")
          Process.exit(1)
      end
    [_, root] ->
      if !run_checkout_sweep(root) do
        Process.exit(1)
      end
    _ ->
      IO.eprintln("Usage: repo-sweep [--hourly] /absolute/path/to/checkouts")
      Process.exit(2)
  end
end
