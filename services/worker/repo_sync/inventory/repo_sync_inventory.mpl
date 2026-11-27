from RepoSyncAttempt import set_repo_sync_scope_in
from RepoSyncAuthority import RepoSyncBasis
from RepoSyncRun import RepoSyncRunKey

pub struct RepoSyncInventoryScope do
  key :: RepoSyncRunKey
  installation_id :: Int
  repository_id :: Int
  git_ref :: String
  basis :: RepoSyncBasis
  head_sha :: String
  extractor_version :: Int
end

struct InventoryScopeRow do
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
end deriving(Row)

pub struct RepoSyncInventoryBlob do
  sha :: String
  byte_size :: Int
end

pub type RepoSyncInventoryExclusion do
  IgnoredDirectory
  UnsupportedPath
  NonRegular
  FileTooLarge
  LineTooLong
end

pub type RepoSyncInventoryItem do
  VerifiedBlob(RepoSyncInventoryBlob)
  Excluded(RepoSyncInventoryExclusion)
end

pub struct RepoSyncInventoryInput do
  path :: String
  item :: RepoSyncInventoryItem
end

pub struct RepoSyncInventorySeal do
  revision :: Int
  head_sha :: String
  extractor_version :: Int
  coverage_digest :: String
  inventory_digest :: String
  entry_count :: Int
  total_bytes :: Int
  chunk_count :: Int
end deriving(Row, Json)

pub struct RepoSyncInventoryEntry do
  ordinal :: Int
  path :: String
  blob_sha :: Option<String>
  byte_size :: Option<Int>
  kind :: Option<String>
  reason :: Option<String>
  chunk_no :: Option<Int>
end deriving(Row, Json)

## Pass the original claimed Jobs context and a bind_worker application pool.
## Begin checkout I/O only after success. Page writes and seal recheck the fence.
pub fn read_repo_sync_inventory_scope(pool :: PoolHandle, context :: String) -> RepoSyncInventoryScope!String do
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
    let rows = Pg.query_as(tx, "SELECT * FROM public.repo_sync_read_inventory_scope($1::jsonb)",
      [context], InventoryScopeRow.from_row)?
    case rows do
      [row] ->
        let scope = row?
        Ok(RepoSyncInventoryScope {
          key: RepoSyncRunKey { revision: scope.revision, project_id: scope.project_id, org_id: scope.org_id },
          installation_id: scope.installation_id,
          repository_id: scope.repository_id,
          git_ref: scope.git_ref,
          basis: RepoSyncBasis { deletion_epoch: scope.deletion_epoch, generation: scope.generation },
          head_sha: scope.head_sha,
          extractor_version: scope.extractor_version
        })
      _ -> Err("expected one repo.sync inventory scope")
    end
  end)
end

pub fn exclusion_code(exclusion :: RepoSyncInventoryExclusion) -> String do
  case exclusion do
    RepoSyncInventoryExclusion.IgnoredDirectory -> "ignored_directory"
    RepoSyncInventoryExclusion.UnsupportedPath -> "unsupported_path"
    RepoSyncInventoryExclusion.NonRegular -> "non_regular"
    RepoSyncInventoryExclusion.FileTooLarge -> "file_too_large"
    RepoSyncInventoryExclusion.LineTooLong -> "line_too_long"
  end
end

fn encode_entry(entry :: RepoSyncInventoryInput) -> String do
  case entry.item do
    RepoSyncInventoryItem.VerifiedBlob(blob) ->
      Json.encode(json { path: entry.path, blob_sha: blob.sha, byte_size: blob.byte_size })
    RepoSyncInventoryItem.Excluded(reason) ->
      Json.encode(json { path: entry.path, reason: exclusion_code(reason) })
  end
end

## Pass the original live inventory Jobs context inside a read-committed transaction.
pub fn record_repo_sync_inventory_page_in(tx :: borrow PgConn, key :: RepoSyncRunKey,
  context :: String, entries :: List<RepoSyncInventoryInput>) -> Unit!String do
  if List.length(entries) > 200 do
    return Err("repo.sync inventory page exceeds 200 entries")
  end
  let page = String.join(List.map(entries, encode_entry), ",")
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let _ = Pg.query(tx,
    "SELECT public.repo_sync_record_inventory_page($1::jsonb, $2::bigint, $3::jsonb)",
    [context, "#{key.revision}", "[#{page}]"])?
  Ok(())
end

## Compare with the full verified checkout identity, including explicit exclusions.
pub fn seal_repo_sync_inventory_in(tx :: borrow PgConn, key :: RepoSyncRunKey, context :: String,
  expected_count :: Int, expected_coverage :: String) -> RepoSyncInventorySeal!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let rows = Pg.query_as(tx,
    "SELECT * FROM public.repo_sync_seal_inventory($1::jsonb, $2::bigint, $3::integer, $4)",
    [context, "#{key.revision}", "#{expected_count}", expected_coverage], RepoSyncInventorySeal.from_row)?
  case rows do
    [row] -> row
    _ -> Err("expected one repo.sync inventory seal")
  end
end

pub fn read_repo_sync_inventory_in(tx :: borrow PgConn, key :: RepoSyncRunKey) -> Option<RepoSyncInventorySeal>!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let rows = Pg.query_as(tx, "SELECT * FROM public.repo_sync_read_inventory($1::bigint)",
    ["#{key.revision}"], RepoSyncInventorySeal.from_row)?
  case rows do
    [] -> Ok(None)
    [row] -> Ok(Some(row?))
    _ -> Err("expected one repo.sync inventory receipt")
  end
end

fn read_entries_in(tx :: borrow PgConn, key :: RepoSyncRunKey, digest :: String, cursor :: Int,
  chunk :: String) -> List<RepoSyncInventoryEntry>!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let rows = Pg.query_as(tx,
    "SELECT * FROM public.repo_sync_read_inventory_entries($1::bigint, $2, $3::integer, nullif($4, '')::integer)",
    ["#{key.revision}", digest, "#{cursor}", chunk], RepoSyncInventoryEntry.from_row)?
  let entries = for row in rows do
    row?
  end
  Ok(entries)
end

## Start at ordinal zero and use the last returned ordinal to advance.
pub fn read_repo_sync_inventory_page_in(tx :: borrow PgConn, key :: RepoSyncRunKey, digest :: String,
  cursor :: Int) -> List<RepoSyncInventoryEntry>!String do
  read_entries_in(tx, key, digest, cursor, "")
end

## A chunk contains only source files and is addressed by its one-based number.
pub fn read_repo_sync_inventory_chunk_in(tx :: borrow PgConn, key :: RepoSyncRunKey, digest :: String,
  chunk :: Int) -> List<RepoSyncInventoryEntry>!String do
  read_entries_in(tx, key, digest, 0, "#{chunk}")
end
