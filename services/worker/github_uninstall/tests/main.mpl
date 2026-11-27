from GithubUninstall import (
  UninstallReceipt, UninstallCheckoutTarget, UninstallCheckoutResult,
  record_verified_terminal_uninstall, uninstall_checkout_targets, remove_uninstall_checkout
)

fn number(text :: String) -> Int!String do
  Option.ok_or(String.to_int(text), "invalid fixture ID")
end

fn run(pool :: PoolHandle, args :: List<String>) -> String!String do
  let command = List.get(args, 0)
  let installation = number(List.get(args, 1))?
  case command do
    "record" ->
      let receipt = record_verified_terminal_uninstall(pool, installation)?
      Ok(case receipt do
        UninstallRecorded -> "recorded"
        UninstallLegacyRevoked -> "legacy_revoked"
        UninstallInvalid -> "invalid"
      end)
    "list" ->
      let rows = uninstall_checkout_targets(pool, installation)?
      let lines = for row in rows do
        let target = row.target
        let state = if row.completed do "complete" else "pending" end
        "#{target.installation_id}|#{target.org_id}|#{target.project_id}|#{target.repo_id}|#{state}"
      end
      Ok(String.join(lines, "\n"))
    _ ->
      let target = UninstallCheckoutTarget {
        installation_id: installation,
        org_id: List.get(args, 2),
        project_id: number(List.get(args, 3))?,
        repo_id: number(List.get(args, 4))?
      }
      let outcome = remove_uninstall_checkout(pool, target, fn(owned) do
        println("called #{owned.installation_id}|#{owned.org_id}|#{owned.project_id}|#{owned.repo_id}")
        if command == "fail" do return Err("fixture cleanup failed") end
        Ok(())
      end)?
      Ok(case outcome do
        CheckoutRemoved -> "removed"
        CheckoutAlreadyRemoved -> "already_removed"
        CheckoutTargetMissing -> "missing"
      end)
  end
end

fn fixture() -> String!String do
  let pool = Pool.open(Env.get("BIND_GITHUB_UNINSTALL_GATE_PG", ""), 1, 1, 5000)?
  let result = run(pool, List.drop(Env.args(), 1))
  Pool.close(pool)
  result
end

fn main() do
  case fixture() do
    Ok(value) -> println(value)
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
