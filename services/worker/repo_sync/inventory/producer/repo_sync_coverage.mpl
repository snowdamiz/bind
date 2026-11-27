from CheckoutPath import retained_path, skipped_directory, source_name
from IncrementalCheckout import Checkout, RepositoryTransport, read_verified_checkout_file
from RepoSyncInventory import (
  RepoSyncInventoryBlob, RepoSyncInventoryExclusion, RepoSyncInventoryInput,
  RepoSyncInventoryItem, exclusion_code
)
from RepoSyncInventoryTree import RepoSyncInventoryTree, RepoSyncTreeLeaf, inventory_tree_complete

pub struct RepoSyncCoverageSlice do
  tree_key :: String
  start :: Int
  entry_count :: Int
  total_bytes :: Int
  rows :: String
  digest :: String
end deriving(Json)

pub struct RepoSyncCoveragePage do
  entries :: List<RepoSyncInventoryInput>
  coverage :: RepoSyncCoverageSlice
end

pub struct RepoSyncCoverage do
  entry_count :: Int
  total_bytes :: Int
  digest :: String
end

type BlobPolicy do
  VerifyBlob(Int, Bool)
  SkipBlob(RepoSyncInventoryExclusion)
end

fn classify(leaf :: RepoSyncTreeLeaf) -> BlobPolicy do
  let parts = String.split(leaf.path, "/")
  if List.any(List.take(parts, List.length(parts) - 1), skipped_directory) do
    return SkipBlob(RepoSyncInventoryExclusion.IgnoredDirectory)
  end
  if !retained_path(leaf.path) do
    return SkipBlob(RepoSyncInventoryExclusion.UnsupportedPath)
  end
  let source = source_name(List.last(parts))
  let limit = if source do 524288 else 1048576 end
  case leaf.byte_size do
    None -> SkipBlob(RepoSyncInventoryExclusion.NonRegular)
    Some(size) when size > limit -> SkipBlob(RepoSyncInventoryExclusion.FileTooLarge)
    Some(size) -> VerifyBlob(size, source)
  end
end

fn verify_blob(checkout :: Checkout, leaf :: RepoSyncTreeLeaf, size :: Int, source :: Bool,
  transport :: RepositoryTransport) -> RepoSyncInventoryItem!String do
  let bytes = read_verified_checkout_file(checkout, leaf.path, leaf.sha, size, transport)?
  if source do
    let code = Result.map_err(Bytes.to_utf8(bytes), fn _ -> "repo.sync source is not UTF-8" end)?
    # Count Unicode scalars after LF, allowing one optional trailing CR.
    if Regex.is_match(~r/(?m)^[^\n]{2000}(?:[^\r\n]|\r[^\n])/, code) do
      return Ok(RepoSyncInventoryItem.Excluded(RepoSyncInventoryExclusion.LineTooLong))
    end
  end
  Ok(RepoSyncInventoryItem.VerifiedBlob(RepoSyncInventoryBlob { sha: leaf.sha, byte_size: size }))
end

fn read_page(checkout :: Checkout, leaves :: List<RepoSyncTreeLeaf>,
  start :: Int, end_index :: Int, json_room :: Int, read_room :: Int,
  reversed :: List<RepoSyncInventoryInput>, transport :: RepositoryTransport) -> List<RepoSyncInventoryInput>!String do
  if start == end_index do
    return Ok(List.reverse(reversed))
  end
  let leaf = List.get(leaves, start)
  # A JSON path byte can expand to six bytes. Include space for the other
  # fields, their delimiters and PostgreSQL's JSONB rendering.
  let json_size = 6 * Bytes.length(Bytes.from_utf8(leaf.path)) + 128
  let policy = classify(leaf)
  let read_size = case policy do
    VerifyBlob(size, _) -> size
    SkipBlob(_) -> 0
  end
  if json_size > json_room || read_size > read_room do
    return Ok(List.reverse(reversed))
  end
  let item = case policy do
    VerifyBlob(size, source) -> verify_blob(checkout, leaf, size, source, transport)?
    SkipBlob(reason) -> RepoSyncInventoryItem.Excluded(reason)
  end
  let entry = RepoSyncInventoryInput { path: leaf.path, item: item }
  read_page(checkout, leaves, start + 1, end_index, json_room - json_size, read_room - read_size,
    [entry] ++ reversed, transport)
end

fn hash(text :: String) -> String do
  Crypto.sha256_hex(Bytes.from_utf8(text))
end

fn canonical_row(entry :: RepoSyncInventoryInput) -> String do
  let path_hash = hash(entry.path)
  let value = case entry.item do
    RepoSyncInventoryItem.VerifiedBlob(blob) -> "#{blob.sha}:#{blob.byte_size}"
    RepoSyncInventoryItem.Excluded(reason) -> exclusion_code(reason)
  end
  "#{path_hash}:#{value}\n"
end

fn retained_bytes(entries :: List<RepoSyncInventoryInput>) -> Int do
  List.reduce(entries, 0, fn bytes, entry ->
    case entry.item do
      RepoSyncInventoryItem.VerifiedBlob(blob) -> bytes + blob.byte_size
      RepoSyncInventoryItem.Excluded(_) -> bytes
    end
  end)
end

fn tree_key(tree :: RepoSyncInventoryTree) -> String do
  "#{tree.installation_id}/#{tree.repository_id}/#{tree.head_sha}/#{tree.root_sha}"
end

## Use start zero, then advance by the returned entry_count. The caller can
## persist the coverage slice alongside its page write and release the checkout.
pub fn produce_inventory_page(tree :: RepoSyncInventoryTree, checkout :: Checkout, start :: Int,
  max_entries :: Int, transport :: RepositoryTransport) -> RepoSyncCoveragePage!String do
  if !inventory_tree_complete(tree) do
    return Err("repo.sync coverage requires a complete Git tree")
  end
  let commit = checkout.commit
  if commit.sha != tree.head_sha || commit.repository.installation_id != tree.installation_id
    || commit.repository.repository_id != tree.repository_id do
    return Err("repo.sync checkout does not match the Git tree commit")
  end
  let count = List.length(tree.leaves)
  if start < 0 || start >= count || max_entries < 1 || max_entries > 200 do
    return Err("invalid repo.sync inventory page range")
  end
  let end_index = Math.min(count, start + max_entries)
  let entries = read_page(checkout, tree.leaves, start, end_index, 2097150, 20971520, [], transport)?
  let rows = String.join(List.map(entries, canonical_row), "")
  Ok(RepoSyncCoveragePage {
    entries: entries,
    coverage: RepoSyncCoverageSlice {
      tree_key: tree_key(tree), start: start, entry_count: List.length(entries),
      total_bytes: retained_bytes(entries), rows: rows, digest: hash(rows)
    }
  })
end

fn validate_slices(slices :: List<RepoSyncCoverageSlice>, key :: String, count :: Int) -> Int!String do
  let initial :: Result<(Int, Int), String> = Ok((0, 0))
  let progress = List.reduce(slices, initial, fn previous, slice do
    let (cursor, total_bytes) = previous?
    if slice.tree_key != key || slice.start != cursor || slice.entry_count < 1
      || slice.entry_count > 200 || slice.entry_count > count - cursor
      || slice.total_bytes < 0 || slice.total_bytes > 20971520
      || slice.digest != hash(slice.rows) do
      return Err("invalid repo.sync coverage slice")
    end
    let bytes = total_bytes + slice.total_bytes
    if bytes > 2147483648 do
      return Err("repo.sync coverage exceeds retained byte limit")
    end
    Ok((cursor + slice.entry_count, bytes))
  end)
  let (cursor, bytes) = progress?
  if cursor != count do
    return Err("repo.sync coverage slices do not cover the Git tree")
  end
  Ok(bytes)
end

## Pass trusted producer slices from the same tree in offset order. Compute
## the seal input from their canonical rows independently of PostgreSQL entries.
pub fn finish_inventory_coverage(tree :: RepoSyncInventoryTree,
  slices :: List<RepoSyncCoverageSlice>) -> RepoSyncCoverage!String do
  if !inventory_tree_complete(tree) do
    return Err("repo.sync coverage requires a complete Git tree")
  end
  let count = List.length(tree.leaves)
  let total_bytes = validate_slices(slices, tree_key(tree), count)?
  let rows = String.join(List.map(slices, fn slice -> slice.rows end), "")
  Ok(RepoSyncCoverage { entry_count: count, total_bytes: total_bytes, digest: hash(rows) })
end
