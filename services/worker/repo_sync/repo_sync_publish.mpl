from RepoSyncAttempt import lock_repo_sync_lease_in
from RepoSyncAuthority import (
  RepoSyncArgs,
  RepoSyncSelection,
  RepoSyncTarget,
  resolve_repo_sync_page
)
from RepoSyncDriver import RepoSyncHeadRead, check_repo_sync_provider_head
from RepoSyncRun import (
  RepoSyncFileDisposition,
  RepoSyncRun,
  RepoSyncRunState,
  RepoSyncSeal,
  lock_repo_sync_publish_scope_in,
  publish_repo_sync_manifest_in
)

pub struct RepoSyncPublicationInput do
  seal :: RepoSyncSeal
  files :: List<RepoSyncFileDisposition>
end

pub struct RepoSyncPublisher do
  database_url :: String
  provider_timeout_ms :: Int
  read_resolution :: Fun(RepoSyncRun) -> RepoSyncPublicationInput!String
  read_head :: Fun(RepoSyncTarget, Int) -> RepoSyncHeadRead!String
end

pub type RepoSyncPublicationResult do
  SyncPublished(RepoSyncRun)
  SyncReobservationQueued
  SyncPublicationObsolete
  SyncPublicationHeadUnavailable
  SyncPublicationRetryAt(Int)
end

struct PendingPublication do
  run :: RepoSyncRun
  target :: RepoSyncTarget
end

type PublishPreparation do
  PublicationReady(PendingPublication)
  PublicationAlreadyCommitted(RepoSyncRun)
  PublicationStopped
end

fn resolve_target_in(tx :: borrow PgConn, run :: RepoSyncRun) -> RepoSyncTarget!String do
  let args = RepoSyncArgs {
    installation_id: run.installation_id,
    repository_id: run.repository_id,
    selection: RepoSyncSelection.ExplicitLink(run.key.project_id, run.git_ref)
  }
  case resolve_repo_sync_page(tx, args, None, 1)? do
    [target] when target.org_id == run.key.org_id
      && target.basis.generation == run.basis.generation
      && target.basis.deletion_epoch == run.basis.deletion_epoch -> Ok(target)
    _ -> Err("repo.sync publish target changed")
  end
end

fn prepare_in(tx :: borrow PgConn, context :: String) -> PublishPreparation!String do
  case lock_repo_sync_publish_scope_in(tx, context)? do
    None -> Ok(PublicationStopped)
    Some(run) -> case run.state do
      RepoSyncRunState.Accepted(_) -> Ok(PublicationAlreadyCommitted(run))
      RepoSyncRunState.Cancelled -> Ok(PublicationStopped)
      RepoSyncRunState.Active ->
        let target = resolve_target_in(tx, run)?
        lock_repo_sync_lease_in(tx, context)?
        Ok(PublicationReady(PendingPublication { run: run, target: target }))
    end
  end
end

fn queue_reobservation_in(tx :: borrow PgConn,
  context :: String) -> RepoSyncPublicationResult!String do
  case lock_repo_sync_publish_scope_in(tx, context)? do
    None -> Ok(SyncPublicationObsolete)
    Some(run) -> case run.state do
      RepoSyncRunState.Accepted(_) -> Ok(SyncPublished(run))
      RepoSyncRunState.Cancelled -> Ok(SyncPublicationObsolete)
      RepoSyncRunState.Active ->
        let args = json {
          project_id: run.key.project_id,
          installation_id: run.installation_id,
          repository_id: run.repository_id,
          ref: run.git_ref
        }
        let spec = json {
          worker: "repo.sync",
          queue: "github",
          version: 1,
          request_key: "repo.sync.reobserve.v1/#{run.key.revision}",
          args: args
        }
        let receipt = Json.parse(Jobs.enqueue_in(tx, "bind-github", Json.encode(spec))?)?
        if Json.as_bool(Json.object_get(receipt, "conflict")?)? do
          return Err("repo.sync reobservation request conflict")
        end
        lock_repo_sync_lease_in(tx, context)?
        Ok(SyncReobservationQueued)
    end
  end
end

fn read_and_publish(pool :: PoolHandle,
  context :: String,
  config :: RepoSyncPublisher,
  pending :: PendingPublication,
  inputs :: RepoSyncPublicationInput,
  cutoff_ns :: Int) -> RepoSyncPublicationResult!String do
  let now = Monotonic.now_nanos()
  let per_read = now + config.provider_timeout_ms * 1_000_000
  let deadline = if per_read < cutoff_ns do
    per_read
  else
    cutoff_ns
  end
  if now >= deadline do
    return Err("repo.sync publish deadline elapsed")
  end
  let read_head = config.read_head
  let read = read_head(pending.target, deadline)?
  if Monotonic.now_nanos() >= deadline do
    return Err("repo.sync provider read deadline elapsed")
  end
  case read do
    HeadDeferred(at) -> Ok(SyncPublicationRetryAt(at))
    HeadUnavailable -> Ok(SyncPublicationHeadUnavailable)
    ObservedHead(observed) ->
      let head = check_repo_sync_provider_head(pending.target, observed)?
      if head != pending.run.head_sha do
        return Repo.transaction(pool,
          fn(tx :: borrow PgConn) do queue_reobservation_in(tx, context) end)
      end
      let run = Repo.transaction(pool,
        fn(tx :: borrow PgConn) do publish_repo_sync_manifest_in(tx,
          context,
          pending.run.key,
          head,
          inputs.seal,
          inputs.files) end)?
      Ok(SyncPublished(run))
  end
end

fn publish_job(pool :: PoolHandle,
  context :: String,
  config :: RepoSyncPublisher,
  deadline_ns :: Int) -> RepoSyncPublicationResult!String do
  case Repo.transaction(pool, fn(tx :: borrow PgConn) do prepare_in(tx, context) end)? do
    PublicationStopped -> Ok(SyncPublicationObsolete)
    PublicationAlreadyCommitted(run) -> Ok(SyncPublished(run))
    PublicationReady(pending) ->
      let read_resolution = config.read_resolution
      let inputs = read_resolution(pending.run)?
      case Repo.transaction(pool,
        fn(tx :: borrow PgConn) do lock_repo_sync_publish_scope_in(tx, context) end)? do
        None -> Ok(SyncPublicationObsolete)
        Some(run) -> case run.state do
          RepoSyncRunState.Accepted(_) -> Ok(SyncPublished(run))
          RepoSyncRunState.Cancelled -> Ok(SyncPublicationObsolete)
          RepoSyncRunState.Active -> read_and_publish(pool,
            context,
            config,
            pending,
            inputs,
            deadline_ns)
        end
      end
  end
end

## Load the immutable staged resolution in its own scoped transaction. The
## provider callback runs after a fresh authority check releases its locks.
pub fn publish_repo_sync_job(context :: String,
  config :: RepoSyncPublisher,
  deadline_ns :: Int) -> RepoSyncPublicationResult!String do
  if config.provider_timeout_ms < 1 || config.provider_timeout_ms > 60_000 do
    return Err("invalid repo.sync publisher settings")
  end
  if Monotonic.now_nanos() >= deadline_ns do
    return Err("repo.sync publish deadline elapsed")
  end
  let pool = Pool.open(config.database_url, 1, 1, 3_000)?
  let result = publish_job(pool, context, config, deadline_ns)
  Pool.close(pool)
  result
end
