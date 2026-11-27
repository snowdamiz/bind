from GithubLifecycle import LifecycleOutcome, dispatch_installation_lifecycle_loopback
from GithubUninstall import UninstallReceipt

fn fixture() -> LifecycleOutcome!String do
  let pool = Pool.open(Env.get("GITHUB_LIFECYCLE_GATE_PG", ""), 1, 1, 5000)?
  let outcome = dispatch_installation_lifecycle_loopback(pool,
    Env.get("GITHUB_LIFECYCLE_GATE_JOB", ""),
    Env.get_int("GITHUB_LIFECYCLE_GATE_APP", 0),
    fn -> Ok(Env.get("GITHUB_LIFECYCLE_GATE_JWT", "")) end,
    Env.get_int("GITHUB_LIFECYCLE_GATE_PORT", 0))
  Pool.close(pool)
  outcome
end

fn main() do
  case fixture() do
    Ok(OutsideInstallationLifecycle) -> println("outside")
    Ok(Held(reason)) -> println("held: #{reason}")
    Ok(ActiveOrUnclaimed) -> println("available")
    Ok(Suspended) -> println("suspended")
    Ok(AlreadyRevoked) -> println("revoked")
    Ok(TerminalUninstall(UninstallRecorded)) -> println("recorded")
    Ok(TerminalUninstall(UninstallLegacyRevoked)) -> println("legacy revoked")
    Ok(TerminalUninstall(UninstallInvalid)) -> println("invalid uninstall")
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
