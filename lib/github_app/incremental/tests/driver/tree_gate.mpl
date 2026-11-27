from GithubTree import (
  GitTreeCursor,
  GitTreeEntry,
  GitTreeEntryKind,
  GitTreeRead,
  GitTreeReadMode,
  read_commit_tree,
  read_tree
)
from IncrementalCheckout import CheckoutCommit, RepositoryTransport

fn describe(entry :: GitTreeEntry) -> String do
  let info = case entry.kind do
    TreeDirectory -> "directory"
    TreeFile(size) -> "file #{size}"
    TreeSymlink -> "symlink"
    TreeSubmodule -> "submodule"
  end
  "#{entry.path} #{info} #{entry.sha}"
end

fn direct_walk(root :: GitTreeCursor, transport :: RepositoryTransport) -> String!String do
  case read_tree(root, DirectTree, transport)? do
    TruncatedTree -> Ok("truncated")
    CompleteTree([entry]) ->
      case entry.kind do
        TreeDirectory ->
          let next = GitTreeCursor { commit: root.commit, path: entry.path, tree_sha: entry.sha }
          case read_tree(next, DirectTree, transport)? do
            CompleteTree(children) -> Ok(String.join(List.map(children, describe), "\n"))
            TruncatedTree -> Ok("truncated")
          end
        _ -> Err("fixture expected a directory")
      end
    _ -> Err("fixture expected one root entry")
  end
end

pub fn tree_case(mode :: String,
  commit :: CheckoutCommit,
  transport :: RepositoryTransport) -> String!String do
  let root = read_commit_tree(commit, transport)?
  let first = if mode == "tree-direct" do
    DirectTree
  else
    RecursiveTree
  end
  case read_tree(root, first, transport)? do
    CompleteTree(entries) ->
      if mode == "tree-count" do
        return Ok("#{List.length(entries)}")
      end
      Ok(String.join(List.map(entries, describe), "\n"))
    TruncatedTree ->
      if mode == "tree-walk" do
        return direct_walk(root, transport)
      end
      Ok("truncated")
  end
end
