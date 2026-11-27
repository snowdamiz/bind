from RepoSyncAuthority import (
  RepoSyncArgs,
  RepoSyncSelection,
  RepoSyncTarget,
  decode_repo_sync_args,
  lock_repo_sync_target_in
)

pub fn decode_repo_sync_job(body :: Json) -> RepoSyncArgs!String do
  let worker = Json.as_string(Json.object_get(body, "worker")?)?
  let version = Json.as_int(Json.object_get(body, "version")?)?
  let queue = Json.as_string(Json.object_get(body, "queue")?)?
  if worker != "repo.sync" || version != 1 || queue != "github" do
    return Err("repo.sync job does not match the index target")
  end
  decode_repo_sync_args(Json.object_get(body, "args")?)
end

pub fn validate_repo_sync_job_target(body :: Json, target :: RepoSyncTarget) -> Unit!String do
  let args = decode_repo_sync_job(body)?
  if args.installation_id != target.installation_id || args.repository_id != target.repository_id do
    return Err("repo.sync job does not match the index target")
  end
  case args.selection do
    RepoSyncSelection.ExplicitLink(project, ref) ->
      if project != target.project_id || ref != target.git_ref do
        return Err("repo.sync job does not select this project and ref")
      end
    RepoSyncSelection.CoalescedPush -> ()
  end
  Ok(())
end

## Check the same lease again before committing a write begun under the fence.
pub fn lock_repo_sync_lease_in(tx :: borrow PgConn, context :: String) -> Unit!String do
  let rows = Pg.query(tx,
    "SELECT public.lock_repo_sync_index_attempt($1::jsonb) AS allowed",
    [context])?
  case rows do
    [row] when Map.get(row, "allowed") == "t" -> Ok(())
    _ -> Err("repo.sync attempt no longer owns its lease")
  end
end

pub fn bound_repo_sync_read_in(tx :: borrow PgConn) -> Unit!String do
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

pub fn set_repo_sync_scope_in(tx :: borrow PgConn, org_id :: String, project_id :: Int) -> Unit!String do
  let rows = Pg.query(tx,
    """
    SELECT (current_user = 'bind_worker') AS worker,
           set_config('lock_timeout', '500ms', true),
           set_config('statement_timeout', '3s', true),
           set_config('transaction_timeout', '5s', true),
           set_config('bind.org_id', $1, true),
           set_config('bind.project_id', $2, true)
    """,
    [org_id, "#{project_id}"])?
  if Map.get(List.head(rows), "worker") != "t" do
    return Err("repo.sync access checks require bind_worker")
  end
  Ok(())
end

## Use a short transaction before provider work and again in the write
## transaction. Commit before performing a network read.
pub fn lock_repo_sync_authority_in(tx :: borrow PgConn,
  context :: String,
  target :: RepoSyncTarget) -> Unit!String do
  validate_repo_sync_job_target(Json.parse(context)?, target)?
  set_repo_sync_scope_in(tx, target.org_id, target.project_id)?
  if !lock_repo_sync_target_in(tx, target)? do
    return Err("repo.sync index target is no longer authoritative")
  end
  lock_repo_sync_lease_in(tx, context)
end
