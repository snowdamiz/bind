from RepoSyncAttempt import bound_repo_sync_read_in, set_repo_sync_scope_in
from RepoSyncAuthority import RepoSyncBasis, RepoSyncTarget

pub struct RepoSyncObservation do
  ticket :: Int
  target :: RepoSyncTarget
end

pub struct RepoSyncRunKey do
  project_id :: Int
  org_id :: String
  revision :: Int
end

pub struct RepoSyncBase do
  revision :: Int
  head_sha :: String
end

pub struct RepoSyncSeal do
  inventory_digest :: String
  resolution_digest :: String
end

pub type RepoSyncFileOutcome do
  FileIndexHash(String)
  ParserPoison
  ParserExcluded
end

pub struct RepoSyncFileDisposition do
  ordinal :: Int
  outcome :: RepoSyncFileOutcome
end

pub type RepoSyncRunState do
  Active
  Cancelled
  Accepted(RepoSyncSeal)
end

pub struct RepoSyncRun do
  key :: RepoSyncRunKey
  installation_id :: Int
  repository_id :: Int
  git_ref :: String
  basis :: RepoSyncBasis
  head_sha :: String
  extractor_version :: Int
  base :: Option<RepoSyncBase>
  state :: RepoSyncRunState
end

## The bind-github inventory job is keyed by the admitted revision.
pub fn repo_sync_inventory_job(revision :: Int) -> Json do
  let args = json { phase: "inventory", revision: revision }
  json {
    worker: "repo.sync", queue: "github", version: 1,
    request_key: "repo.sync.inventory.v1/#{revision}",
    args: args
  }
end

## Enqueue this phase when resolved source coverage is complete.
pub fn repo_sync_publish_job(revision :: Int) -> Json do
  let args = json { phase: "publish", revision: revision }
  json {
    worker: "repo.sync",
    queue: "github",
    version: 1,
    request_key: "repo.sync.publish.v1/#{revision}",
    args: args
  }
end

struct RunRow do
  revision :: Int
  project_id :: Int
  org_id :: String
  installation_id :: Int
  repo_id :: Int
  git_ref :: String
  deletion_epoch :: Int
  generation :: String
  head_sha :: String
  extractor_version :: Int
  base_revision :: Option<Int>
  base_head_sha :: Option<String>
  state :: String
  inventory_digest :: Option<String>
  resolution_digest :: Option<String>
end deriving(Row)

struct TicketRow do
  ticket :: Int
end deriving(Row)

fn decode_run(row :: RunRow) -> RepoSyncRun!String do
  let base = case (row.base_revision, row.base_head_sha) do
    (Some(revision), Some(head_sha)) -> Some(RepoSyncBase { revision: revision, head_sha: head_sha })
    (None, None) -> None
    _ -> return Err("invalid repo.sync incremental base")
  end
  let state = case (row.state, row.inventory_digest, row.resolution_digest) do
    ("active", None, None) -> RepoSyncRunState.Active
    ("cancelled", None, None) -> RepoSyncRunState.Cancelled
    ("accepted", Some(inventory), Some(resolution)) ->
      RepoSyncRunState.Accepted(RepoSyncSeal { inventory_digest: inventory, resolution_digest: resolution })
    _ -> return Err("invalid repo.sync run state")
  end
  Ok(RepoSyncRun {
    key: RepoSyncRunKey { project_id: row.project_id, org_id: row.org_id, revision: row.revision },
    installation_id: row.installation_id,
    repository_id: row.repo_id,
    git_ref: row.git_ref,
    basis: RepoSyncBasis { deletion_epoch: row.deletion_epoch, generation: row.generation },
    head_sha: row.head_sha,
    extractor_version: row.extractor_version,
    base: base,
    state: state
  })
end

fn target_params(target :: RepoSyncTarget) -> List<String> do
  let basis = target.basis
  ["#{target.project_id}", target.org_id, "#{target.installation_id}", "#{target.repository_id}",
    target.git_ref, "#{basis.deletion_epoch}", basis.generation]
end

fn query_run(tx :: borrow PgConn, sql :: String, params :: List<String>) -> Option<RepoSyncRun>!String do
  case Pg.query_as(tx, sql, params, RunRow.from_row)? do
    [] -> Ok(None)
    [row] -> Ok(Some(decode_run(row?)?))
    _ -> Err("expected one repo.sync run")
  end
end

## Commit the reservation before asking the provider for this target's head.
pub fn reserve_repo_sync_observation_in(tx :: borrow PgConn, context :: String,
  target :: RepoSyncTarget) -> RepoSyncObservation!String do
  set_repo_sync_scope_in(tx, target.org_id, target.project_id)?
  let rows = Pg.query_as(tx,
    "SELECT public.repo_sync_reserve_observation($1::jsonb, $2::bigint, $3::uuid,
        $4::bigint, $5::bigint, $6, $7::bigint, $8) AS ticket",
    [context] ++ target_params(target), TicketRow.from_row)?
  case rows do
    [row] ->
      let value = row?
      Ok(RepoSyncObservation { ticket: value.ticket, target: target })
    _ -> Err("expected one repo.sync observation ticket")
  end
end

## Pass the original live Jobs context and the exact head returned for this ticket.
## None means a newer admission won. Use this transaction for durable phase intents.
pub fn admit_repo_sync_observation_in(tx :: borrow PgConn, context :: String, observation :: RepoSyncObservation,
  provider_head :: String, extractor_version :: Int) -> Option<RepoSyncRun>!String do
  let target = observation.target
  set_repo_sync_scope_in(tx, target.org_id, target.project_id)?
  query_run(tx,
    "SELECT * FROM public.repo_sync_admit_observation($1::jsonb, $2::bigint, $3::public.repo_git_sha, $4::integer,
        $5::bigint, $6::uuid, $7::bigint, $8::bigint, $9, $10::bigint, $11)",
    [context, "#{observation.ticket}", provider_head, "#{extractor_version}"] ++ target_params(target))
end

## The current revision lock lasts through commit, including across coverage and manifest writes.
pub fn lock_repo_sync_run_in(tx :: borrow PgConn, key :: RepoSyncRunKey) -> Option<RepoSyncRun>!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  query_run(tx, "SELECT * FROM public.repo_sync_lock_run($1::bigint)", ["#{key.revision}"])
end

## Authorize the exact committed publish phase in a fresh transaction.
pub fn lock_repo_sync_publish_scope_in(tx :: borrow PgConn, context :: String) -> Option<RepoSyncRun>!String do
  bound_repo_sync_read_in(tx)?
  query_run(tx, "SELECT * FROM public.repo_sync_lock_publish_scope($1::jsonb)", [context])
end

## Phase handlers also fence their own Jobs attempt in the same transaction.
pub fn lock_repo_sync_phase_in(tx :: borrow PgConn, key :: RepoSyncRunKey) -> RepoSyncRun!String do
  case lock_repo_sync_run_in(tx, key)? do
    Some(run) ->
      case run.state do
        RepoSyncRunState.Active -> Ok(run)
        _ -> Err("repo.sync run is no longer active")
      end
    None -> Err("repo.sync revision is no longer current")
  end
end

pub fn cancel_repo_sync_run_in(tx :: borrow PgConn, key :: RepoSyncRunKey) -> Bool!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let rows = Pg.query(tx, "SELECT public.repo_sync_cancel_run($1::bigint) AS cancelled", ["#{key.revision}"])?
  case rows do
    [row] -> Ok(Map.get(row, "cancelled") == "t")
    _ -> Err("expected one repo.sync cancellation result")
  end
end

## Receipt update for the original run schema, used in its migration gate.
pub fn accept_repo_sync_manifest_in(tx :: borrow PgConn, key :: RepoSyncRunKey, provider_head :: String,
  seal :: RepoSyncSeal, file_index_ids :: List<Int>) -> RepoSyncRun!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let ids = String.join(List.map(file_index_ids, fn id -> "#{id}" end), ",")
  let accepted = query_run(tx,
    "SELECT * FROM public.repo_sync_accept_manifest($1::bigint, $2::public.repo_git_sha, $3, $4, $5::bigint[])",
    ["#{key.revision}", provider_head, seal.inventory_digest, seal.resolution_digest, "{#{ids}}"])?
  case accepted do
    Some(run) -> Ok(run)
    None -> Err("expected a repo.sync manifest receipt")
  end
end

fn encode_disposition(file :: RepoSyncFileDisposition) -> String do
  let value = case file.outcome do
    FileIndexHash(hash) -> hash
    ParserPoison -> "poison"
    ParserExcluded -> "excluded"
  end
  Json.encode(json { ordinal: file.ordinal, outcome: value })
end

## Read the exact provider head before opening the transaction. Supply the
## resolver's disposition for every source ordinal in the sealed inventory.
pub fn publish_repo_sync_manifest_in(tx :: borrow PgConn,
  context :: String,
  key :: RepoSyncRunKey,
  provider_head :: String,
  seal :: RepoSyncSeal,
  files :: List<RepoSyncFileDisposition>) -> RepoSyncRun!String do
  if List.length(files) > 50000 do
    return Err("repo.sync publication has too many file dispositions")
  end
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let outcomes = String.join(List.map(files, encode_disposition), ",")
  let accepted = query_run(tx,
    "SELECT * FROM public.repo_sync_publish_manifest($1::jsonb, $2::bigint, $3::public.repo_git_sha, $4, $5, $6::jsonb)",
    [
      context,
      "#{key.revision}",
      provider_head,
      seal.inventory_digest,
      seal.resolution_digest,
      "[#{outcomes}]"
    ])?
  case accepted do
    Some(run) -> Ok(run)
    None -> Err("expected a repo.sync publication receipt")
  end
end

## Exact acknowledgement lookup, including after a newer revision became current.
pub fn read_repo_sync_receipt_in(tx :: borrow PgConn, key :: RepoSyncRunKey) -> Option<RepoSyncRun>!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  query_run(tx, "SELECT * FROM public.repo_sync_read_receipt($1::bigint)", ["#{key.revision}"])
end
