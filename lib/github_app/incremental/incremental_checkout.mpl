from CheckoutPath import encode_contents_path, retained_path, valid_relative_path

pub struct RepositoryScope do
  installation_id :: Int
  repository_id :: Int
end

pub struct CheckoutCommit do
  repository :: RepositoryScope
  sha :: String
end

pub struct RepositoryResponse do
  status :: Int
  body :: String
end

# The caller resolves these exact IDs to an authorized repository. The callback
# sends a repository-relative GET for JSON and enforces the response byte limit.
pub type RepositoryTransport = Fun(RepositoryScope, String, Int) -> RepositoryResponse!String

pub struct Checkout do
  commit :: CheckoutCommit
  archive_root :: String
  overlays :: List<Map<String, Option<Bytes>>>
end

pub type FullSyncReason do
  ForcePush
  NonFastForward
  CompareUnavailable
  CompareFileLimit
  SourceFileLimit
  ContentsIdentityMismatch
end

pub type IncrementalResult do
  Updated(Checkout, List<String>)
  FullSyncRequired(FullSyncReason)
end

struct FileChange do
  removed_path :: Option<String>
  new_blob :: Option<(String, String)>
end

type Contents do
  FileBytes(Bytes)
  Omitted
  IdentityMismatch
end

fn valid_sha(sha :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha) && sha != "0000000000000000000000000000000000000000"
end

fn valid_commit(commit :: CheckoutCommit) -> Bool do
  commit.repository.installation_id > 0
    && commit.repository.repository_id > 0
    && valid_sha(commit.sha)
end

# The caller supplies the trusted checkout cache and the wrapper preserved by
# mesh-archive, or None if the publisher already removed the wrapper.
pub fn open_archive_checkout(checkouts :: String,
  commit :: CheckoutCommit,
  wrapper :: Option<String>) -> Checkout!String do
  if checkouts == "" || !valid_commit(commit) do
    return Err("invalid archive checkout identity")
  end
  let root = "#{checkouts}/#{commit.repository.repository_id}/#{commit.sha}"
  let archive_root = case wrapper do
    None -> root
    Some(name) ->
      if !valid_relative_path(name) || String.contains(name, "/") do
        return Err("invalid archive checkout wrapper")
      end
      "#{root}/#{name}"
  end
  Ok(Checkout { commit: commit, archive_root: archive_root, overlays: [] })
end

fn string_field(value :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(value, key)?)
end

fn kept(path :: String) -> Option<String> do
  if retained_path(path) do
    Some(path)
  else
    None
  end
end

fn file_change(file :: Json, path :: String) -> FileChange!String do
  let status = string_field(file, "status")?
  let removed = case status do
    "removed" -> kept(path)
    "renamed" -> kept(string_field(file, "previous_filename")?)
    "added" | "modified" | "copied" | "changed" | "unchanged" -> None
    _ -> return Err("unsupported compare file status")
  end
  let blob = if status == "removed" || status == "unchanged" || !retained_path(path) do
    None
  else
    let sha = string_field(file, "sha")?
    if !valid_sha(sha) do
      return Err("invalid compare blob SHA")
    end
    Some((path, sha))
  end
  Ok(FileChange { removed_path: removed, new_blob: blob })
end

fn changes_at(files :: Json,
  index :: Int,
  count :: Int,
  seen :: Set<String>,
  changes :: List<FileChange>) -> List<FileChange>!String do
  if index == count do
    return Ok(List.reverse(changes))
  end
  let file = Json.array_get(files, index)?
  let path = string_field(file, "filename")?
  if Set.contains(seen, path) do
    return Err("duplicate compare filename")
  end
  let change = file_change(file, path)?
  let relevant = case (change.removed_path, change.new_blob) do
    (None, None) -> changes
    _ -> [change] ++ changes
  end
  changes_at(files, index + 1, count, Set.add(seen, path), relevant)
end

fn fetch_contents(commit :: CheckoutCommit,
  path :: String,
  expected_blob :: Option<String>,
  transport :: RepositoryTransport) -> Contents!String do
  let target = "/contents/#{encode_contents_path(path)}?ref=#{commit.sha}"
  let response = transport(commit.repository, target, 2097152)?
  if response.status == 404 && Option.is_none(expected_blob) do
    return Ok(Omitted)
  end
  if response.status != 200 do
    return Err("GitHub contents returned HTTP #{response.status}")
  end
  let file = Json.parse(response.body)?
  case Json.array_length(file) do
    Ok(_) ->
      if Option.is_none(expected_blob) do
        return Ok(Omitted)
      end
      return Ok(IdentityMismatch)
    Err(_) -> ()
  end
  if string_field(file, "path")? != path do
    return Ok(IdentityMismatch)
  end
  let kind = string_field(file, "type")?
  case kind do
    "dir" | "symlink" | "submodule" -> return Ok(Omitted)
    "file" -> ()
    _ -> return Err("unsupported contents file type")
  end
  # The Contents API may label submodules as files.
  case Json.object_get(file, "submodule_git_url") do
    Ok(url) when !Json.is_null(url) -> return Ok(Omitted)
    _ -> ()
  end
  let sha = string_field(file, "sha")?
  if !valid_sha(sha) || Option.unwrap_or(expected_blob, sha) != sha do
    return Ok(IdentityMismatch)
  end
  let size = Json.as_int(Json.object_get(file, "size")?)?
  if size > 1048576 do
    return Ok(Omitted)
  end
  if size < 0 || string_field(file, "encoding")? != "base64" do
    return Err("invalid contents encoding or size")
  end
  let encoded = string_field(file, "content")?
  let bytes = Bytes.from_base64(String.replace(String.replace(encoded, "\r", ""), "\n", ""))?
  if Bytes.length(bytes) != size do
    return Err("contents length does not match its declared size")
  end
  Ok(FileBytes(bytes))
end

fn removal_paths(changes :: List<FileChange>,
  overlay :: Map<String, Option<Bytes>>) -> Map<String, Option<Bytes>> do
  case changes do
    [] -> overlay
    change :: rest ->
      case change.removed_path do
        None -> removal_paths(rest, overlay)
        Some(path) -> removal_paths(rest, Map.put(overlay, path, None))
      end
  end
end

fn fetch_changes(changes :: List<FileChange>,
  commit :: CheckoutCommit,
  transport :: RepositoryTransport,
  overlay :: Map<String, Option<Bytes>>) -> Option<Map<String, Option<Bytes>>>!String do
  case changes do
    [] -> Ok(Some(overlay))
    change :: rest ->
      case change.new_blob do
        None -> fetch_changes(rest, commit, transport, overlay)
        Some((path, sha)) ->
          case fetch_contents(commit, path, Some(sha), transport)? do
            IdentityMismatch -> Ok(None)
            Omitted -> fetch_changes(rest, commit, transport, Map.put(overlay, path, None))
            FileBytes(bytes) -> fetch_changes(rest,
              commit,
              transport,
              Map.put(overlay, path, Some(bytes)))
          end
      end
  end
end

pub fn advance_checkout(parent :: Checkout,
  head :: CheckoutCommit,
  forced :: Bool,
  transport :: RepositoryTransport) -> IncrementalResult!String do
  let base = parent.commit
  if !valid_commit(base)
    || !valid_commit(head)
    || base.repository.installation_id != head.repository.installation_id
    || base.repository.repository_id != head.repository.repository_id do
    return Err("incremental checkout requires matching repository scope and full commit SHAs")
  end
  if forced do
    return Ok(FullSyncRequired(ForcePush))
  end
  if base.sha == head.sha do
    return Ok(Updated(parent, []))
  end
  let response = transport(head.repository, "/compare/#{base.sha}...#{head.sha}", 16777216)?
  if response.status == 404 do
    return Ok(FullSyncRequired(CompareUnavailable))
  end
  if response.status != 200 do
    return Err("GitHub compare returned HTTP #{response.status}")
  end
  let compare = Json.parse(response.body)?
  let status = string_field(compare, "status")?
  if status == "behind" || status == "diverged" do
    return Ok(FullSyncRequired(NonFastForward))
  end
  if status != "ahead"
    || string_field(Json.object_get(compare, "base_commit")?, "sha")? != base.sha do
    return Err("compare response does not match the pinned base commit")
  end
  if string_field(Json.object_get(compare, "merge_base_commit")?, "sha")? != base.sha do
    return Ok(FullSyncRequired(NonFastForward))
  end
  let commits = Json.object_get(compare, "commits")?
  let commit_count = Json.array_length(commits)?
  if commit_count == 0
    || string_field(Json.array_get(commits, commit_count - 1)?, "sha")? != head.sha do
    return Err("compare response does not match the pinned head commit")
  end
  let files = Json.object_get(compare, "files")?
  let file_count = Json.array_length(files)?
  if file_count >= 300 do
    return Ok(FullSyncRequired(CompareFileLimit))
  end
  let changes = changes_at(files, 0, file_count, Set.new(), [])?
  if List.length(changes) > 200 do
    return Ok(FullSyncRequired(SourceFileLimit))
  end
  let removals = removal_paths(changes, Map.new())
  case fetch_changes(changes, head, transport, removals)? do
    None -> Ok(FullSyncRequired(ContentsIdentityMismatch))
    Some(overlay) ->
      let checkout = Checkout {
        commit: head,
        archive_root: parent.archive_root,
        overlays: [overlay] ++ parent.overlays
      }
      let paths = List.sort(Map.keys(overlay),
        fn a, b -> if a == b do
          0
        else if a < b do
          -1
        else
          1
        end end)
      Ok(Updated(checkout, paths))
  end
end

fn overlay_entry(overlays :: List<Map<String, Option<Bytes>>>,
  path :: String) -> Option<Option<Bytes>> do
  case overlays do
    [] -> None
    overlay :: rest ->
      if Map.has_key(overlay, path) do
        Some(Map.get(overlay, path))
      else
        overlay_entry(rest, path)
      end
  end
end

fn read_archive_bytes(path :: String, offset :: Int, length :: Int) -> Bytes!String do
  # File.read_bytes accepts at most 64 KiB. Join ranges in pairs.
  if length > 65536 do
    let half = length / 2
    let left = read_archive_bytes(path, offset, half)?
    let right = read_archive_bytes(path, offset + half, length - half)?
    return Bytes.concat(left, right)
  end
  let chunk = File.read_bytes(path, offset, length)?
  if Bytes.length(chunk) != length do
    return Err("archive cache file ended during read")
  end
  Ok(chunk)
end

fn read_archive_file(root :: String, path :: String) -> Option<Bytes> do
  let local = "#{root}/#{path}"
  case File.size(local) do
    Ok(0) -> Some(Bytes.empty())
    Ok(size) when size <= 1048576 ->
      case read_archive_bytes(local, 0, size) do
        Ok(bytes) -> Some(bytes)
        Err(_) -> None
      end
    _ -> None
  end
end

pub fn read_checkout_file(checkout :: Checkout,
  path :: String,
  transport :: RepositoryTransport) -> Option<Bytes>!String do
  if !valid_commit(checkout.commit) || !valid_relative_path(path) do
    return Err("invalid checkout file identity")
  end
  if !retained_path(path) do
    return Ok(None)
  end
  case overlay_entry(checkout.overlays, path) do
    Some(entry) -> return Ok(entry)
    None -> ()
  end
  case read_archive_file(checkout.archive_root, path) do
    Some(bytes) -> return Ok(Some(bytes))
    None -> ()
  end
  case fetch_contents(checkout.commit, path, None, transport)? do
    FileBytes(bytes) -> Ok(Some(bytes))
    Omitted -> Ok(None)
    IdentityMismatch -> Err("contents response does not match the requested checkout file")
  end
end
