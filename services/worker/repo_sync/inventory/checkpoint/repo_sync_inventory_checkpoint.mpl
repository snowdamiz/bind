from GithubTree import GitTreeCursor, GitTreeEntry, GitTreeEntryKind
from IncrementalCheckout import Checkout, CheckoutCommit, RepositoryScope, RepositoryTransport
from RepoSyncAttempt import set_repo_sync_scope_in
from RepoSyncAuthority import RepoSyncBasis
from RepoSyncCoverage import RepoSyncCoveragePage, RepoSyncCoverageSlice, produce_inventory_page
from RepoSyncInventory import RepoSyncInventoryInput, RepoSyncInventoryItem, RepoSyncInventoryScope, RepoSyncInventorySeal, exclusion_code
from RepoSyncInventoryTree import RepoSyncInventoryTree, RepoSyncTreeLeaf, inventory_tree_complete
from RepoSyncRun import RepoSyncRunKey

pub struct RepoSyncCoverageWindow do
  root_sha :: String
  offset :: Int
  leaves :: List<RepoSyncTreeLeaf>
end

pub type RepoSyncInventoryWork do
  ReadInventoryRoot
  ReadInventoryDirectory(GitTreeCursor)
  VerifyInventoryWindow(RepoSyncCoverageWindow)
  SealInventory
  InventoryStepCommitted
end

pub struct RepoSyncInventoryCheckpoint do
  scope :: RepoSyncInventoryScope
  work :: RepoSyncInventoryWork
end

struct CheckpointRow do
  revision :: Int
  project_id :: Int
  org_id :: String
  installation_id :: Int
  repository_id :: Int
  git_ref :: String
  deletion_epoch :: Int
  generation :: String
  head_sha :: String
  extractor_version :: Int
  work :: String
  root_sha :: Option<String>
  directory_path :: Option<String>
  directory_sha :: Option<String>
  coverage_offset :: Option<Int>
  leaves :: Option<String>
end deriving(Row)

pub fn inventory_checkout_commit(scope :: RepoSyncInventoryScope) -> CheckoutCommit do
  CheckoutCommit {
    repository: RepositoryScope { installation_id: scope.installation_id, repository_id: scope.repository_id },
    sha: scope.head_sha
  }
end

fn decode_work(row :: CheckpointRow, scope :: RepoSyncInventoryScope) -> RepoSyncInventoryWork!String do
  case row.work do
    "root" -> Ok(RepoSyncInventoryWork.ReadInventoryRoot)
    "directory" ->
      let path = Option.unwrap_or(row.directory_path, "")
      let sha = Option.ok_or(row.directory_sha, "repo.sync missing directory SHA")?
      Ok(RepoSyncInventoryWork.ReadInventoryDirectory(GitTreeCursor {
        commit: inventory_checkout_commit(scope), path: path, tree_sha: sha
      }))
    "coverage" ->
      let root = Option.ok_or(row.root_sha, "repo.sync missing tree SHA")?
      let offset = Option.ok_or(row.coverage_offset, "repo.sync missing coverage offset")?
      let leaves = Json.parse(Option.ok_or(row.leaves, "repo.sync missing tree leaves")?)?
      let count = Json.array_length(leaves)?
      let decoded = for index in 0..count do
        RepoSyncTreeLeaf.from_json(Json.array_get(leaves, index)?)?
      end
      Ok(RepoSyncInventoryWork.VerifyInventoryWindow(RepoSyncCoverageWindow {
        root_sha: root, offset: offset, leaves: decoded
      }))
    "seal" -> Ok(RepoSyncInventoryWork.SealInventory)
    "committed" -> Ok(RepoSyncInventoryWork.InventoryStepCommitted)
    _ -> Err("invalid repo.sync inventory checkpoint work")
  end
end

## Use the original Jobs context and an application pool authenticated as bind_worker.
## The lookup commits before the caller acquires a checkout or reads the provider.
pub fn read_inventory_checkpoint(pool :: PoolHandle, context :: String) -> RepoSyncInventoryCheckpoint!String do
  Repo.transaction(pool, fn(tx :: borrow PgConn) do
    let settings = Pg.query(tx, """
      SELECT current_user = 'bind_worker' AS worker,
             set_config('lock_timeout', '500ms', true),
             set_config('statement_timeout', '3s', true),
             set_config('transaction_timeout', '5s', true)
      """, [])?
    if Map.get(List.head(settings), "worker") != "t" do
      return Err("repo.sync access checks require bind_worker")
    end
    let rows = Pg.query_as(tx, "SELECT * FROM public.repo_sync_read_inventory_checkpoint($1)",
      [context], CheckpointRow.from_row)?
    case rows do
      [result] ->
        let row = result?
        let scope = RepoSyncInventoryScope {
          key: RepoSyncRunKey { revision: row.revision, project_id: row.project_id, org_id: row.org_id },
          installation_id: row.installation_id, repository_id: row.repository_id, git_ref: row.git_ref,
          basis: RepoSyncBasis { deletion_epoch: row.deletion_epoch, generation: row.generation },
          head_sha: row.head_sha, extractor_version: row.extractor_version
        }
        Ok(RepoSyncInventoryCheckpoint { scope: scope, work: decode_work(row, scope)? })
      _ -> Err("expected one repo.sync inventory checkpoint")
    end
  end)
end

fn commit_in(tx :: borrow PgConn, key :: RepoSyncRunKey, context :: String, work :: String,
  payload :: String) -> List<Result<RepoSyncInventorySeal, String>>!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  Pg.query_as(tx, """
    SELECT * FROM public.repo_sync_commit_inventory_checkpoint($1, $2::bigint, $3, $4::jsonb)
    """, [context, "#{key.revision}", work, payload], RepoSyncInventorySeal.from_row)
end

struct TreeNode do
  path :: String
  sha :: String
  byte_size :: Option<Int>
  directory :: Bool
end deriving(Json)

fn encode_node(path :: String, sha :: String, size :: Option<Int>, directory :: Bool) -> String do
  Json.encode(TreeNode.to_json(TreeNode { path: path, sha: sha, byte_size: size, directory: directory }))
end

fn json_array(encoded :: List<String>) -> Json!String do
  let joined = String.join(encoded, ",")
  Json.parse("[#{joined}]")
end

## Persist the result of start_inventory_tree with the next receipt.
pub fn commit_inventory_root_in(tx :: borrow PgConn, key :: RepoSyncRunKey, context :: String,
  tree :: RepoSyncInventoryTree) -> Unit!String do
  let truncated = !inventory_tree_complete(tree)
  if truncated do
    case tree.pending do
      [root] ->
        if root.path != "" || root.sha != tree.root_sha do
          return Err("invalid repo.sync inventory root cursor")
        end
      _ -> return Err("expected one repo.sync inventory root cursor")
    end
  end
  let entries = json_array(List.map(tree.leaves, fn leaf -> encode_node(leaf.path, leaf.sha, leaf.byte_size, false) end))?
  let payload = json {
    installation_id: tree.installation_id, repository_id: tree.repository_id, head_sha: tree.head_sha,
    root_sha: tree.root_sha, directory_count: tree.directory_count, truncated: truncated, entries: entries
  }
  let _ = commit_in(tx, key, context, "root", Json.encode(payload))?
  Ok(())
end

fn encode_directory_node(entry :: GitTreeEntry) -> String do
  case entry.kind do
    GitTreeEntryKind.TreeDirectory -> encode_node(entry.path, entry.sha, None, true)
    GitTreeEntryKind.TreeFile(bytes) -> encode_node(entry.path, entry.sha, Some(bytes), false)
    _ -> encode_node(entry.path, entry.sha, None, false)
  end
end

## Persist a complete direct response for the cursor from ReadInventoryDirectory.
pub fn commit_inventory_directory_in(tx :: borrow PgConn, key :: RepoSyncRunKey, context :: String,
  cursor :: GitTreeCursor, entries :: List<GitTreeEntry>) -> Unit!String do
  let nodes = json_array(List.map(entries, encode_directory_node))?
  let commit = cursor.commit
  let repository = commit.repository
  let payload = json {
    installation_id: repository.installation_id, repository_id: repository.repository_id,
    head_sha: commit.sha, path: cursor.path, sha: cursor.tree_sha, entries: nodes
  }
  let _ = commit_in(tx, key, context, "directory", Json.encode(payload))?
  Ok(())
end

## Verify at most the producer's existing 200 paths and 20 MiB in one attempt.
pub fn produce_inventory_window(scope :: RepoSyncInventoryScope, window :: RepoSyncCoverageWindow,
  checkout :: Checkout, max_entries :: Int, transport :: RepositoryTransport) -> RepoSyncCoveragePage!String do
  let tree = RepoSyncInventoryTree {
    installation_id: scope.installation_id, repository_id: scope.repository_id, head_sha: scope.head_sha,
    root_sha: window.root_sha, directory_count: 0, pending: [], leaves: window.leaves
  }
  let page = produce_inventory_page(tree, checkout, 0, max_entries, transport)?
  let slice = page.coverage
  Ok(%{page | coverage: %{slice | start: window.offset}})
end

fn encode_entry(entry :: RepoSyncInventoryInput) -> String do
  case entry.item do
    RepoSyncInventoryItem.VerifiedBlob(blob) ->
      Json.encode(json { path: entry.path, blob_sha: blob.sha, byte_size: blob.byte_size })
    RepoSyncInventoryItem.Excluded(reason) ->
      Json.encode(json { path: entry.path, reason: exclusion_code(reason) })
  end
end

## Commit the inventory page, producer slice, and next Jobs receipt together.
pub fn commit_inventory_window_in(tx :: borrow PgConn, key :: RepoSyncRunKey, context :: String,
  page :: RepoSyncCoveragePage) -> Unit!String do
  let entries = json_array(List.map(page.entries, encode_entry))?
  let payload = json { entries: entries, coverage: RepoSyncCoverageSlice.to_json(page.coverage) }
  let _ = commit_in(tx, key, context, "coverage", Json.encode(payload))?
  Ok(())
end

pub fn seal_inventory_checkpoint_in(tx :: borrow PgConn, key :: RepoSyncRunKey,
  context :: String) -> RepoSyncInventorySeal!String do
  let rows = commit_in(tx, key, context, "seal", "{}")?
  case rows do
    [seal] -> seal
    _ -> Err("expected one repo.sync inventory checkpoint seal")
  end
end
