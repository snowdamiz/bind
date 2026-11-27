from GithubTree import (
  GitTreeCursor, GitTreeEntry, GitTreeEntryKind, GitTreeRead, GitTreeReadMode,
  read_commit_tree, read_tree
)
from IncrementalCheckout import CheckoutCommit, RepositoryScope, RepositoryTransport

pub struct RepoSyncTreeLeaf do
  path :: String
  sha :: String
  byte_size :: Option<Int>
end deriving(Json)

pub struct RepoSyncTreeDirectory do
  path :: String
  sha :: String
end deriving(Json)

## Persist this producer checkpoint under the admitted run's authority.
## An empty pending list signifies a complete, UTF-8 ordered leaf enumeration.
pub struct RepoSyncInventoryTree do
  installation_id :: Int
  repository_id :: Int
  head_sha :: String
  root_sha :: String
  directory_count :: Int
  pending :: List<RepoSyncTreeDirectory>
  leaves :: List<RepoSyncTreeLeaf>
end deriving(Json)

pub fn inventory_tree_commit(tree :: RepoSyncInventoryTree) -> CheckoutCommit do
  CheckoutCommit {
    repository: RepositoryScope {
      installation_id: tree.installation_id, repository_id: tree.repository_id
    },
    sha: tree.head_sha
  }
end

pub fn inventory_tree_complete(tree :: RepoSyncInventoryTree) -> Bool do
  List.length(tree.pending) == 0
end

fn is_directory(entry :: GitTreeEntry) -> Bool do
  case entry.kind do
    GitTreeEntryKind.TreeDirectory -> true
    _ -> false
  end
end

fn leaf(entry :: GitTreeEntry) -> RepoSyncTreeLeaf do
  let size = case entry.kind do
    GitTreeEntryKind.TreeFile(bytes) -> Some(bytes)
    _ -> None
  end
  RepoSyncTreeLeaf { path: entry.path, sha: entry.sha, byte_size: size }
end

fn check_tree_bounds(leaves :: Int, directories :: Int) -> Unit!String do
  if leaves > 50000 || directories > 100000 do
    return Err("repo.sync Git tree exceeds inventory bounds")
  end
  Ok(())
end

## A truncated recursive result only establishes the cursor for a direct walk.
pub fn start_inventory_tree(commit :: CheckoutCommit,
  transport :: RepositoryTransport) -> RepoSyncInventoryTree!String do
  let root = read_commit_tree(commit, transport)?
  let tree = RepoSyncInventoryTree {
    installation_id: commit.repository.installation_id,
    repository_id: commit.repository.repository_id, head_sha: commit.sha,
    root_sha: root.tree_sha, directory_count: 0, pending: [], leaves: []
  }
  case read_tree(root, GitTreeReadMode.RecursiveTree, transport)? do
    GitTreeRead.TruncatedTree ->
      Ok(%{tree | pending: [RepoSyncTreeDirectory { path: "", sha: root.tree_sha }]})
    GitTreeRead.CompleteTree(entries) ->
      let leaves = List.map(List.filter(entries, fn entry -> !is_directory(entry) end), leaf)
      let directories = List.length(entries) - List.length(leaves)
      check_tree_bounds(List.length(leaves), directories)?
      Ok(%{tree | leaves: leaves, directory_count: directories})
  end
end

fn compare_paths(a :: RepoSyncTreeLeaf, b :: RepoSyncTreeLeaf) -> Int do
  if a.path < b.path do
    -1
  else if a.path == b.path do
    0
  else
    1
  end
end

fn read_direct_trees(commit :: CheckoutCommit, pending :: List<RepoSyncTreeDirectory>,
  requests :: Int, leaf_count :: Int, directory_count :: Int,
  pages :: List<List<RepoSyncTreeLeaf>>,
  transport :: RepositoryTransport) -> (List<RepoSyncTreeDirectory>, Int, List<List<RepoSyncTreeLeaf>>)!String do
  if requests == 0 || List.length(pending) == 0 do
    return Ok((pending, directory_count, pages))
  end
  let directory = List.head(pending)
  let cursor = GitTreeCursor { commit: commit, path: directory.path, tree_sha: directory.sha }
  let entries = case read_tree(cursor, GitTreeReadMode.DirectTree, transport)? do
    GitTreeRead.CompleteTree(entries) -> entries
    GitTreeRead.TruncatedTree -> return Err("repo.sync direct Git tree is truncated")
  end
  let children = List.map(List.filter(entries, is_directory),
    fn entry -> RepoSyncTreeDirectory { path: entry.path, sha: entry.sha } end)
  let leaves = List.map(List.filter(entries, fn entry -> !is_directory(entry) end), leaf)
  let new_leaves = leaf_count + List.length(leaves)
  let new_directories = directory_count + List.length(children)
  check_tree_bounds(new_leaves, new_directories)?
  let remaining = List.tail(pending)
  let next = if List.length(children) == 0 do remaining else children ++ remaining end
  read_direct_trees(commit, next, requests - 1,
    new_leaves, new_directories, [leaves] ++ pages, transport)
end

## Each direct response must be complete. Keep its returned directory cursors
## in the checkpoint until a later attempt has read them.
pub fn advance_inventory_tree(tree :: RepoSyncInventoryTree, max_requests :: Int,
  transport :: RepositoryTransport) -> RepoSyncInventoryTree!String do
  if max_requests < 1 || max_requests > 200 do
    return Err("repo.sync direct Git tree request limit must be between 1 and 200")
  end
  if inventory_tree_complete(tree) do
    return Ok(tree)
  end
  let (pending, directories, pages) = read_direct_trees(inventory_tree_commit(tree), tree.pending,
    max_requests, List.length(tree.leaves), tree.directory_count, [], transport)?
  let leaves = tree.leaves ++ List.flatten(pages)
  let ordered = if List.length(pending) == 0 do
    List.sort(leaves, compare_paths)
  else
    leaves
  end
  Ok(%{tree | pending: pending, leaves: ordered, directory_count: directories})
end
