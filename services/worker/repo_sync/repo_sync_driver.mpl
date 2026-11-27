from RepoSyncAttempt import (
  decode_repo_sync_job, lock_repo_sync_authority_in, lock_repo_sync_lease_in, set_repo_sync_scope_in
)
from RepoSyncAuthority import RepoSyncArgs, RepoSyncCursor, RepoSyncSelection, RepoSyncTarget, resolve_repo_sync_page
from RepoSyncRun import (
  RepoSyncObservation, RepoSyncRun, RepoSyncRunState,
  admit_repo_sync_observation_in, reserve_repo_sync_observation_in
)

pub struct RepoSyncProviderHead do
  installation_id :: Int
  repository_id :: Int
  git_ref :: String
  sha :: String
end

pub type RepoSyncHeadRead do
  ObservedHead(RepoSyncProviderHead)
  HeadUnavailable
  HeadDeferred(Int)
end

pub struct RepoSyncInventoryHandoff do
  request_key :: String
  run :: RepoSyncRun
end

pub struct RepoSyncInventoryWrite do
  sql :: String
  params :: List<String>
end

pub type RepoSyncDriveResult do
  SyncObserved
  SyncRetryAt(Int)
end

pub struct RepoSyncDriver do
  database_url :: String
  extractor_version :: Int
  page_size :: Int
  provider_timeout_ms :: Int
  read_head :: Fun(RepoSyncTarget, Int) -> RepoSyncHeadRead!String
  inventory_write :: Fun(RepoSyncInventoryHandoff) -> RepoSyncInventoryWrite!String
end

struct Drive do
  driver :: RepoSyncDriver
  context :: String
  args :: RepoSyncArgs
  deadline_ns :: Int
end

struct CursorRow do
  project_id :: Int
  git_ref :: String
end deriving(Row)

fn cursor(target :: RepoSyncTarget) -> RepoSyncCursor do
  RepoSyncCursor { project_id: target.project_id, git_ref: target.git_ref }
end

fn utc_ms() -> Int = DateTime.to_unix_ms(DateTime.utc_now())

fn bound_page_query_in(tx :: borrow PgConn) -> Unit!String do
  let rows = Pg.query(tx, """
    SELECT current_user = 'bind_worker' AS worker,
           set_config('lock_timeout', '500ms', true),
           set_config('statement_timeout', '3s', true),
           set_config('transaction_timeout', '5s', true)
    """, [])?
  if Map.get(List.head(rows), "worker") != "t" do
    return Err("repo.sync access checks require bind_worker")
  end
  Ok(())
end

fn read_cursor_in(tx :: borrow PgConn, context :: String) -> Option<RepoSyncCursor>!String do
  let rows = Pg.query_as(tx,
    "SELECT * FROM public.repo_sync_read_push_cursor($1::jsonb)", [context], CursorRow.from_row)?
  case rows do
    [] -> Ok(None)
    [row] ->
      let last = row?
      Ok(Some(RepoSyncCursor { project_id: last.project_id, git_ref: last.git_ref }))
    _ -> Err("expected at most one repo.sync push cursor")
  end
end

fn first_cursor(pool :: PoolHandle, drive :: Drive) -> Option<RepoSyncCursor>!String do
  case drive.args.selection do
    RepoSyncSelection.ExplicitLink(_, _) -> Ok(None)
    RepoSyncSelection.CoalescedPush -> Repo.transaction(pool, fn(tx :: borrow PgConn) do
      bound_page_query_in(tx)?
      read_cursor_in(tx, drive.context)
    end)
  end
end

# Preserve the target-then-job lock order used by admission.
# This write rolls back if admission or the inventory handoff fails.
fn advance_cursor_in(tx :: borrow PgConn, drive :: Drive, target :: RepoSyncTarget) -> Bool!String do
  case drive.args.selection do
    RepoSyncSelection.ExplicitLink(_, _) -> Ok(true)
    RepoSyncSelection.CoalescedPush ->
      let rows = Pg.query(tx, """
        SELECT public.repo_sync_advance_push_cursor($1::jsonb, $2::bigint, $3::uuid,
          $4::bigint, $5::bigint, $6, $7::bigint, $8) AS advanced
        """, [drive.context, "#{target.project_id}", target.org_id, "#{target.installation_id}",
          "#{target.repository_id}", target.git_ref, "#{target.basis.deletion_epoch}", target.basis.generation])?
      case rows do
        [row] -> Ok(Map.get(row, "advanced") == "t")
        _ -> Err("expected one repo.sync push cursor result")
      end
  end
end

fn finish_observation_in(tx :: borrow PgConn, drive :: Drive, observation :: RepoSyncObservation,
  head :: Option<String>) -> Unit!String do
  let target = observation.target
  # Cursor advancement also needs the current RLS scope, including when the ref is unavailable.
  set_repo_sync_scope_in(tx, target.org_id, target.project_id)?
  if advance_cursor_in(tx, drive, target)? do
    case head do
      Some(sha) ->
        case admit_repo_sync_observation_in(tx, drive.context, observation, sha, drive.driver.extractor_version)? do
          Some(run) -> case run.state do
            RepoSyncRunState.Active ->
              # PgConn cannot cross an indirect call. Execute the adapter's write here.
              let inventory_write = drive.driver.inventory_write
              let write = inventory_write(RepoSyncInventoryHandoff {
                request_key: "repo.sync.inventory:v1:#{run.key.revision}", run: run
              })?
              let _ = Pg.execute(tx, write.sql, write.params)?
              ()
            _ -> ()
          end
          None -> ()
        end
      None -> lock_repo_sync_authority_in(tx, drive.context, target)?
    end
  end
  lock_repo_sync_lease_in(tx, drive.context)
end

fn observe_target(pool :: PoolHandle, drive :: Drive, target :: RepoSyncTarget) -> RepoSyncDriveResult!String do
  let observation = Repo.transaction(pool, fn(tx :: borrow PgConn) do
    reserve_repo_sync_observation_in(tx, drive.context, target)
  end)?
  let now = Monotonic.now_nanos()
  let per_read = now + drive.driver.provider_timeout_ms * 1_000_000
  let deadline = if per_read < drive.deadline_ns do per_read else drive.deadline_ns end
  if now >= deadline do return Ok(SyncRetryAt(utc_ms() + 1_000)) end
  let read_head = drive.driver.read_head
  let read = read_head(target, deadline)?
  if Monotonic.now_nanos() >= deadline do return Err("repo.sync provider read deadline elapsed") end
  let head = case read do
    HeadDeferred(at) -> return Ok(SyncRetryAt(at))
    HeadUnavailable -> None
    ObservedHead(observed) ->
      if observed.installation_id != target.installation_id || observed.repository_id != target.repository_id
        || observed.git_ref != target.git_ref do
        return Err("repo.sync provider head does not match the target")
      end
      if !Regex.is_match(~r/\A[0-9a-f]{40}\z/, observed.sha)
        || observed.sha == "0000000000000000000000000000000000000000" do
        return Err("invalid repo.sync provider head")
      end
      Some(observed.sha)
  end
  Repo.transaction(pool, fn(tx :: borrow PgConn) do finish_observation_in(tx, drive, observation, head) end)?
  Ok(SyncObserved)
end

fn drive_pages(pool :: PoolHandle, drive :: Drive, position :: Option<RepoSyncCursor>,
  limit :: Int) -> RepoSyncDriveResult!String do
  if Monotonic.now_nanos() >= drive.deadline_ns do return Ok(SyncRetryAt(utc_ms() + 1_000)) end
  let page = Repo.transaction(pool, fn(tx :: borrow PgConn) do
    bound_page_query_in(tx)?
    let page = resolve_repo_sync_page(tx, drive.args, position, limit)?
    if List.length(page) == 0 do lock_repo_sync_lease_in(tx, drive.context)? end
    Ok(page)
  end)?
  if List.length(page) == 0 do return Ok(SyncObserved) end
  for target in page do
    if Monotonic.now_nanos() >= drive.deadline_ns do return Ok(SyncRetryAt(utc_ms() + 1_000)) end
    case observe_target(pool, drive, target)? do
      SyncObserved -> ()
      SyncRetryAt(at) -> return Ok(SyncRetryAt(at))
    end
  end
  case drive.args.selection do
    RepoSyncSelection.ExplicitLink(_, _) -> Ok(SyncObserved)
    RepoSyncSelection.CoalescedPush -> drive_pages(pool, drive, Some(cursor(List.last(page))), limit)
  end
end

fn drive_job(pool :: PoolHandle, drive :: Drive) -> RepoSyncDriveResult!String do
  let limit = case drive.args.selection do
    RepoSyncSelection.ExplicitLink(_, _) -> 1
    RepoSyncSelection.CoalescedPush -> drive.driver.page_size
  end
  drive_pages(pool, drive, first_cursor(pool, drive)?, limit)
end

## Call from a trusted handler with the original Jobs context. The monotonic deadline
## leaves time for the final database transaction and for the Jobs runner to settle.
pub fn observe_repo_sync_job(context :: String, driver :: RepoSyncDriver, deadline_ns :: Int) -> RepoSyncDriveResult!String do
  if driver.extractor_version < 1 || driver.extractor_version > 2147483647
    || driver.page_size < 1 || driver.page_size > 256
    || driver.provider_timeout_ms < 1 || driver.provider_timeout_ms > 60_000 do
    return Err("invalid repo.sync driver settings")
  end
  let args = decode_repo_sync_job(Json.parse(context)?)?
  let pool = Pool.open(driver.database_url, 1, 1, 3_000)?
  let result = drive_job(pool, Drive { driver: driver, context: context, args: args, deadline_ns: deadline_ns })
  Pool.close(pool)
  result
end
