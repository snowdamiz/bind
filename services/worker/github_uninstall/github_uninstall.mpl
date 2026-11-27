pub type UninstallReceipt do
  UninstallRecorded
  UninstallLegacyRevoked
  UninstallInvalid
end

pub struct UninstallCheckoutTarget do
  installation_id :: Int
  org_id :: String
  project_id :: Int
  repo_id :: Int
end

pub struct UninstallCheckoutStatus do
  target :: UninstallCheckoutTarget
  completed :: Bool
end

pub type UninstallCheckoutResult do
  CheckoutRemoved
  CheckoutAlreadyRemoved
  CheckoutTargetMissing
end

struct CheckoutRow do
  org_id :: String
  project_id :: Int
  repo_id :: Int
  completed :: Bool
end deriving(Row)

fn one_value(rows :: List<Map<String, String>>) -> String!String do
  case rows do
    [row] -> Ok(Map.get(row, "value"))
    _ -> Err("expected one GitHub uninstall result")
  end
end

## The caller owns a READ COMMITTED transaction.
pub fn record_verified_terminal_uninstall_in(conn :: borrow PgConn, installation :: Int) -> UninstallReceipt!String do
  let rows = Pg.query(conn,
    "SELECT public.github_record_verified_uninstall($1::bigint) AS value",
    ["#{installation}"])?
  let value = one_value(rows)?
  case value do
    "recorded" -> Ok(UninstallRecorded)
    "legacy_revoked" -> Ok(UninstallLegacyRevoked)
    "invalid" -> Ok(UninstallInvalid)
    _ -> Err("invalid GitHub uninstall receipt")
  end
end

pub fn record_verified_terminal_uninstall(pool :: PoolHandle, installation :: Int) -> UninstallReceipt!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
    record_verified_terminal_uninstall_in(conn, installation)
  end)
end

pub fn uninstall_checkout_targets(pool :: PoolHandle, installation :: Int) -> List<UninstallCheckoutStatus>!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let rows = Pg.query_as(conn,
      "SELECT org_id::text, project_id, repo_id, completed
         FROM public.github_uninstall_checkout_targets($1::bigint)",
      ["#{installation}"], CheckoutRow.from_row)?
    let targets = for result in rows do
      let row = result?
      UninstallCheckoutStatus {
        target: UninstallCheckoutTarget {
          installation_id: installation,
          org_id: row.org_id,
          project_id: row.project_id,
          repo_id: row.repo_id
        },
        completed: row.completed
      }
    end
    Ok(targets)
  end)
end

# The callback must remove only the captured installation's owned checkout
# namespace. It must be safe to retry when the effect succeeded but commit failed.
pub fn remove_uninstall_checkout(pool :: PoolHandle, target :: UninstallCheckoutTarget,
  remove_owned :: Fun(UninstallCheckoutTarget) -> Unit!String) -> UninstallCheckoutResult!String do
  let params = ["#{target.installation_id}", target.org_id, "#{target.project_id}", "#{target.repo_id}"]
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5s'", [])?
    let state = one_value(Pg.query(conn,
      "SELECT public.github_lock_uninstall_checkout($1::bigint, $2::uuid, $3::bigint, $4::bigint) AS value",
      params)?)?
    case state do
      "missing" -> Ok(CheckoutTargetMissing)
      "complete" -> Ok(CheckoutAlreadyRemoved)
      "pending" ->
        let _ = remove_owned(target)?
        let done = one_value(Pg.query(conn,
          "SELECT public.github_finish_uninstall_checkout($1::bigint, $2::uuid, $3::bigint, $4::bigint) AS value",
          params)?)?
        if done != "t" do
          return Err("GitHub uninstall checkout acknowledgement lost its target")
        end
        Ok(CheckoutRemoved)
      _ -> Err("invalid GitHub uninstall checkout state")
    end
  end)
end
