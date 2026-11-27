from GithubTree import GitTreeRead, GitTreeReadMode, read_tree
from IncrementalCheckout import RepositoryResponse, RepositoryScope, open_archive_checkout
from RepoSyncInventory import RepoSyncInventoryScope
from RepoSyncInventoryCheckpoint import (
  RepoSyncInventoryCheckpoint, RepoSyncInventoryWork, commit_inventory_directory_in,
  commit_inventory_root_in, commit_inventory_window_in, inventory_checkout_commit,
  produce_inventory_window, read_inventory_checkpoint, seal_inventory_checkpoint_in
)
from RepoSyncInventoryTree import start_inventory_tree
from RepoSyncRun import RepoSyncRunKey

fn transport(_scope :: RepositoryScope, target :: String, _limit :: Int) -> RepositoryResponse!String do
  let body = File.read(Env.get("GATE_PROVIDER", "") <> target)?
  Ok(RepositoryResponse { status: 200, body: body })
end

fn rollback_when_requested(rollback :: Bool) -> Unit!String do
  if rollback do
    return Err("fixture requested rollback")
  end
  Ok(())
end

fn apply(pool :: PoolHandle, context :: String, checkpoint :: RepoSyncInventoryCheckpoint,
  rollback :: Bool) -> Unit!String do
  let scope :: RepoSyncInventoryScope = checkpoint.scope
  let key :: RepoSyncRunKey = scope.key
  case checkpoint.work do
    RepoSyncInventoryWork.ReadInventoryRoot ->
      let tree = start_inventory_tree(inventory_checkout_commit(scope), transport)?
      Repo.transaction(pool, fn(tx :: borrow PgConn) do
        commit_inventory_root_in(tx, key, context, tree)?
        rollback_when_requested(rollback)
      end)
    RepoSyncInventoryWork.ReadInventoryDirectory(cursor) ->
      let entries = case read_tree(cursor, GitTreeReadMode.DirectTree, transport)? do
        GitTreeRead.CompleteTree(found) -> found
        GitTreeRead.TruncatedTree -> return Err("fixture direct tree is truncated")
      end
      Repo.transaction(pool, fn(tx :: borrow PgConn) do
        commit_inventory_directory_in(tx, key, context, cursor, entries)?
        rollback_when_requested(rollback)
      end)
    RepoSyncInventoryWork.VerifyInventoryWindow(window) ->
      let checkout = open_archive_checkout(Env.get("GATE_CACHE", ""), inventory_checkout_commit(scope), None)?
      let page = produce_inventory_window(scope, window, checkout, 200, transport)?
      Repo.transaction(pool, fn(tx :: borrow PgConn) do
        commit_inventory_window_in(tx, key, context, page)?
        rollback_when_requested(rollback)
      end)
    RepoSyncInventoryWork.SealInventory ->
      Repo.transaction(pool, fn(tx :: borrow PgConn) do
        let _ = seal_inventory_checkpoint_in(tx, key, context)?
        rollback_when_requested(rollback)
      end)
    RepoSyncInventoryWork.InventoryStepCommitted -> Ok(())
  end
end

fn work_label(work :: RepoSyncInventoryWork) -> String do
  case work do
    RepoSyncInventoryWork.ReadInventoryRoot -> "root"
    RepoSyncInventoryWork.ReadInventoryDirectory(cursor) -> "directory:" <> cursor.path
    RepoSyncInventoryWork.VerifyInventoryWindow(window) -> "coverage:#{window.offset}"
    RepoSyncInventoryWork.SealInventory -> "seal"
    RepoSyncInventoryWork.InventoryStepCommitted -> "committed"
  end
end

fn run(context :: String, command :: String, rollback :: Bool) -> String!String do
  let pool = Pool.open(Env.get("GATE_APP_DB", ""), 1, 1, 3000)?
  let result = run_in(pool, context, command, rollback)
  Pool.close(pool)
  result
end

fn run_in(pool :: PoolHandle, context :: String, command :: String, rollback :: Bool) -> String!String do
  let checkpoint = read_inventory_checkpoint(pool, context)?
  if command == "apply" do
    apply(pool, context, checkpoint, rollback)?
  end
  Ok(work_label(checkpoint.work))
end

fn first_attempt_at(context :: String, step :: Int) -> Bool!String do
  let claim = Json.parse(context)?
  let attempt = Json.as_int(Json.object_get(claim, "attempt")?)?
  let args = Json.object_get(claim, "args")?
  case Json.object_get(args, "step") do
    Ok(value) -> Ok(attempt == 1 && Json.as_int(value)? == step)
    Err(_) -> Ok(false)
  end
end

fn handle_inventory(context :: String) -> String!String do
  let rollback = first_attempt_at(context, 4)?
  let lost_settlement = first_attempt_at(context, 5)?
  let _ = run(context, "apply", rollback)?
  if lost_settlement do
    return Ok(Json.encode(json { action: "retry_after", delay_ms: 0 }))
  end
  Ok(Json.encode(json { action: "complete" }))
end

fn handle(context :: String) -> String do
  case handle_inventory(context) do
    Ok(reply) -> reply
    Err("fixture requested rollback") -> Json.encode(json { action: "retry_after", delay_ms: 0 })
    Err(error) -> Json.encode(json { action: "fail", reason: error })
  end
end

fn serve() -> String!String do
  let pool = Pool.open(Env.get("GATE_QUEUE_DB", ""), 1, 4, 5000)?
  Process.install_shutdown_signals()
  let config = Json.parse("""
    {"namespace":"bind-github","queues":{"github":1},"execution":"fresh_process","listen":true,"poll_ms":60000,
     "workers":[{"worker":"repo.sync","version":1}]}
    """)?
  let runner = Jobs.start(pool, config, handle)?
  while !Process.shutdown_requested() do Timer.sleep(20) end
  let _ = Jobs.stop(runner, 1000)?
  let report = Jobs.join(runner)?
  Pool.close(pool)
  Ok(report)
end

fn main() do
  let args = Env.args()
  let command = List.get(args, 1)
  let result = if command == "serve" do
    serve()
  else
    run(List.get(args, 2), command, Env.get("GATE_ROLLBACK", "") == "1")
  end
  case result do
    Ok(value) -> println(value)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
