from CheckoutPath import valid_relative_path
from GitBlob import valid_git_sha
from IncrementalCheckout import CheckoutCommit, RepositoryTransport, valid_commit
from RecordJson import JsonValue, parse_json_value

pub struct GitTreeCursor do
  commit :: CheckoutCommit
  path :: String
  tree_sha :: String
end

pub type GitTreeEntryKind do
  TreeDirectory
  TreeFile(Int)
  TreeSymlink
  TreeSubmodule
end

pub struct GitTreeEntry do
  path :: String
  sha :: String
  kind :: GitTreeEntryKind
end

pub type GitTreeReadMode do
  DirectTree
  RecursiveTree
end

pub type GitTreeRead do
  CompleteTree(List<GitTreeEntry>)
  TruncatedTree
end

fn field(value :: JsonValue, name :: String) -> JsonValue!String do
  case value do
    JsonObject(members) ->
      case List.filter(members, fn member -> Tuple.first(member) == name end) do
        [(_, found)] -> Ok(found)
        _ -> Err("missing or duplicate GitHub tree field #{name}")
      end
    _ -> Err("expected a GitHub tree object")
  end
end

fn string_field(value :: JsonValue, name :: String) -> String!String do
  case field(value, name)? do
    JsonString(found) -> Ok(found)
    _ -> Err("invalid GitHub tree field #{name}")
  end
end

fn sha_field(value :: JsonValue) -> String!String do
  let sha = string_field(value, "sha")?
  if !valid_git_sha(sha) do
    return Err("invalid GitHub tree SHA")
  end
  Ok(sha)
end

fn request(commit :: CheckoutCommit,
  target :: String,
  limit :: Int,
  transport :: RepositoryTransport) -> JsonValue!String do
  let response = Result.map_err(transport(commit.repository, target, limit),
    fn _ -> "GitHub tree transport failed" end)?
  if response.status != 200 do
    return Err("GitHub tree read returned HTTP #{response.status}")
  end
  if Bytes.length(Bytes.from_utf8(response.body)) > limit do
    return Err("GitHub tree response exceeds its byte limit")
  end
  Result.map_err(parse_json_value(response.body), fn _ -> "invalid GitHub tree JSON" end)
end

## The caller supplies the same scoped transport used for commit-pinned Contents reads.
pub fn read_commit_tree(commit :: CheckoutCommit,
  transport :: RepositoryTransport) -> GitTreeCursor!String do
  if !valid_commit(commit) do
    return Err("invalid GitHub tree commit")
  end
  let value = request(commit, "/git/commits/#{commit.sha}", 262144, transport)?
  if sha_field(value)? != commit.sha do
    return Err("GitHub commit SHA does not match the request")
  end
  let tree_sha = sha_field(field(value, "tree")?)?
  Ok(GitTreeCursor { commit: commit, path: "", tree_sha: tree_sha })
end

fn file_size(value :: JsonValue) -> Int!String do
  case field(value, "size")? do
    JsonNumber(token) when Regex.is_match(~r/\A[0-9]+\z/, token) ->
      Option.ok_or(String.to_int(token), "invalid GitHub tree file size")
    _ -> Err("invalid GitHub tree file size")
  end
end

fn entry_kind(value :: JsonValue) -> GitTreeEntryKind!String do
  let kind = string_field(value, "type")?
  let mode = string_field(value, "mode")?
  case (kind, mode) do
    ("tree", "040000") -> Ok(TreeDirectory)
    ("blob", "100644") | ("blob", "100755") -> Ok(TreeFile(file_size(value)?))
    ("blob", "120000") -> Ok(TreeSymlink)
    ("commit", "160000") -> Ok(TreeSubmodule)
    _ -> Err("unsupported GitHub tree entry mode")
  end
end

fn decode_entry(value :: JsonValue, direct :: Bool) -> GitTreeEntry!String do
  let path = string_field(value, "path")?
  # Apply the repository-relative path policy after joining the cursor prefix.
  if direct && String.contains(path, "/") do
    return Err("invalid GitHub tree entry path")
  end
  let sha = sha_field(value)?
  let kind = entry_kind(value)?
  Ok(GitTreeEntry { path: path, sha: sha, kind: kind })
end

fn compare_paths(a :: GitTreeEntry, b :: GitTreeEntry) -> Int do
  if a.path == b.path do
    0
  else if a.path < b.path do
    -1
  else
    1
  end
end

fn ordered_entries(value :: JsonValue, direct :: Bool) -> List<GitTreeEntry>!String do
  let entries = case field(value, "tree")? do
    JsonArray(rows) -> rows
    _ -> return Err("invalid GitHub tree entry list")
  end
  if List.length(entries) > 100000 do
    return Err("GitHub tree has too many entries")
  end
  let decoded = for entry in entries do
    decode_entry(entry, direct)?
  end
  let ordered = List.sort(decoded, compare_paths)
  for index in 1..List.length(ordered) do
    if List.get(ordered, index - 1).path == List.get(ordered, index).path do
      return Err("duplicate GitHub tree entry path")
    end
  end
  Ok(ordered)
end

fn verify_ancestors(entries :: List<GitTreeEntry>) -> Unit!String do
  let directories = List.filter(entries,
    fn entry -> case entry.kind do
      TreeDirectory -> true
      _ -> false
    end end)
  let known = Map.from_list(List.map(directories, fn entry -> (entry.path, true) end))
  for entry in entries do
    let parts = String.split(entry.path, "/")
    let depth = List.length(parts)
    if depth > 1 do
      let parent = String.join(List.take(parts, depth - 1), "/")
      if !Map.has_key(known, parent) do
        return Err("GitHub tree entry has no parent directory")
      end
    end
  end
  Ok(())
end

## A truncated recursive reply supplies no entries. Retry the same cursor with DirectTree,
## then read each TreeDirectory by its returned SHA and joined path.
pub fn read_tree(cursor :: GitTreeCursor,
  mode :: GitTreeReadMode,
  transport :: RepositoryTransport) -> GitTreeRead!String do
  if !valid_commit(cursor.commit)
    || !valid_git_sha(cursor.tree_sha)
    || (cursor.path != "" && !valid_relative_path(cursor.path)) do
    return Err("invalid GitHub tree cursor")
  end
  let direct = case mode do
    DirectTree -> true
    RecursiveTree -> false
  end
  let query = if direct do
    ""
  else
    "?recursive=1"
  end
  let value = request(cursor.commit, "/git/trees/#{cursor.tree_sha}#{query}", 8388608, transport)?
  if sha_field(value)? != cursor.tree_sha do
    return Err("GitHub tree SHA does not match the request")
  end
  case field(value, "truncated")? do
    JsonBool(true) -> return Ok(TruncatedTree)
    JsonBool(false) -> ()
    _ -> return Err("invalid GitHub tree truncation flag")
  end
  let entries = ordered_entries(value, direct)?
  let scoped = for entry in entries do
    let path = if cursor.path == "" do
      entry.path
    else
      "#{cursor.path}/#{entry.path}"
    end
    if !valid_relative_path(path) do
      return Err("invalid GitHub tree entry path")
    end
    GitTreeEntry { path: path, sha: entry.sha, kind: entry.kind }
  end
  if !direct do
    verify_ancestors(entries)?
  end
  Ok(CompleteTree(scoped))
end
