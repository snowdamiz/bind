from RepoSyncAuthority import RepoSyncBasis, RepoSyncTarget, decode_repo_sync_args, resolve_repo_sync_page
from RepoSyncAttempt import set_repo_sync_scope_in
from RepoSyncDriver import RepoSyncHeadRead, RepoSyncProviderHead
from RepoSyncPublish import (
  RepoSyncPublicationInput, RepoSyncPublicationResult, RepoSyncPublisher, publish_repo_sync_job
)
from RepoSyncRun import (
  RepoSyncFileDisposition, RepoSyncFileOutcome, RepoSyncObservation, RepoSyncRun,
  RepoSyncRunKey, RepoSyncRunState, RepoSyncSeal,
  accept_repo_sync_manifest_in, admit_repo_sync_observation_in, cancel_repo_sync_run_in,
  lock_repo_sync_phase_in, lock_repo_sync_run_in, publish_repo_sync_manifest_in,
  read_repo_sync_receipt_in, repo_sync_publish_job, reserve_repo_sync_observation_in
)

fn number(value :: String) -> Int!String do
  Option.ok_or(String.to_int(value), "fixture expected an integer")
end

fn selected(conn :: borrow PgConn) -> RepoSyncTarget!String do
  let args = decode_repo_sync_args(Json.parse(Env.get("GATE_TARGET", ""))?)?
  case resolve_repo_sync_page(conn, args, None, 1)? do
    [target] ->
      let basis = RepoSyncBasis {
        deletion_epoch: target.basis.deletion_epoch,
        generation: Env.get("GATE_GENERATION", target.basis.generation)
      }
      Ok(RepoSyncTarget {
        project_id: target.project_id, org_id: target.org_id, installation_id: target.installation_id,
        repository_id: target.repository_id, git_ref: target.git_ref, full_name: target.full_name,
        is_default: target.is_default, is_release: target.is_release, basis: basis
      })
    _ -> Err("fixture expected one target")
  end
end

fn display(run :: Option<RepoSyncRun>) -> String do
  case run do
    None -> "null"
    Some(value) ->
      let (state, inventory, resolution) = case value.state do
        RepoSyncRunState.Active -> ("active", "", "")
        RepoSyncRunState.Cancelled -> ("cancelled", "", "")
        RepoSyncRunState.Accepted(seal) -> ("accepted", seal.inventory_digest, seal.resolution_digest)
      end
      let (base_revision, base_head) = case value.base do
        Some(base) -> (base.revision, base.head_sha)
        None -> (0, "")
      end
      Json.encode(json {
        revision: value.key.revision, project_id: value.key.project_id, org_id: value.key.org_id,
        installation_id: value.installation_id, repository_id: value.repository_id, git_ref: value.git_ref,
        generation: value.basis.generation, deletion_epoch: value.basis.deletion_epoch,
        head: value.head_sha, version: value.extractor_version, state: state,
        base_revision: base_revision, base_head: base_head, inventory: inventory, resolution: resolution
      })
  end
end

fn reserve(conn :: borrow PgConn, context :: String) -> RepoSyncObservation!String do
  let target = selected(conn)?
  Pg.begin(conn)?
  let observation = reserve_repo_sync_observation_in(conn, context, target)?
  Pg.commit(conn)?
  Ok(observation)
end

fn observe(conn :: borrow PgConn, context :: String, mode :: String) -> String!String do
  let observation = reserve(conn, context)?
  let head = if mode == "hold" do
    println("#{observation.ticket}")
    String.trim(IO.read_line()?)
  else
    Env.get("GATE_HEAD", "")
  end
  Pg.begin(conn)?
  let run = admit_repo_sync_observation_in(conn, context, observation, head, 1)?
  Pg.commit(conn)?
  Ok(display(run))
end

fn record_file(conn :: borrow PgConn, run :: RepoSyncRun, path :: String) -> Int!String do
  let rows = Pg.query(conn,
    "SELECT public.record_repo_file_index($1::bigint, $2::bigint, $3::public.repo_relative_path,
      $4::public.repo_git_sha, decode('abcd', 'hex'), $5::integer, 'ts', '[]'::jsonb) AS id",
    ["#{run.key.project_id}", "#{run.repository_id}", path, run.head_sha, "#{run.extractor_version}"])?
  number(Map.get(List.head(rows), "id"))
end

fn publish(conn :: borrow PgConn, key :: RepoSyncRunKey, mode :: String) -> String!String do
  let current = lock_repo_sync_run_in(conn, key)?
  let run = Option.ok_or(current, "repo.sync revision is no longer current")?
  let id = record_file(conn, run, "publish-#{run.key.revision}.ts")?
  let params = ["#{key.project_id}", "#{run.repository_id}", run.head_sha, "#{run.extractor_version}", "#{id}"]
  if mode != "missing" do
    let _ = Pg.execute(conn,
      "INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
       VALUES ($1::bigint, $2::bigint, $3::public.repo_git_sha, $4::integer, ARRAY[$5::bigint])
       ON CONFLICT DO NOTHING", params)?
    ()
  end
  let seal = RepoSyncSeal {
    inventory_digest: Env.get("GATE_INVENTORY", "abababababababababababababababababababababababababababababababab"),
    resolution_digest: "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd"
  }
  let receipt = accept_repo_sync_manifest_in(conn, key, Env.get("GATE_HEAD", run.head_sha), seal, [id])?
  case mode do
    "hold" ->
      println("locked")
      let _ = IO.read_line()?
      Ok(display(Some(receipt)))
    "rollback" -> Err("fixture rolled back after receiving receipt")
    _ -> Ok(display(Some(receipt)))
  end
end

fn proof_files(raw :: String) -> List<RepoSyncFileDisposition>!String do
  let dispositions = Json.parse(raw)?
  let count = Json.array_length(dispositions)?
  let files = for index in 0..count do
    let file = Json.array_get(dispositions, index)?
    let ordinal = Json.as_int(Json.object_get(file, "ordinal")?)?
    let value = Json.as_string(Json.object_get(file, "outcome")?)?
    let outcome = case value do
      "poison" -> RepoSyncFileOutcome.ParserPoison
      "excluded" -> RepoSyncFileOutcome.ParserExcluded
      _ -> RepoSyncFileOutcome.FileIndexHash(value)
    end
    RepoSyncFileDisposition { ordinal: ordinal, outcome: outcome }
  end
  Ok(files)
end

fn publish_sealed(conn :: borrow PgConn,
  key :: RepoSyncRunKey,
  args :: List<String>) -> String!String do
  let seal = RepoSyncSeal {
    inventory_digest: List.get(args, 5),
    resolution_digest: List.get(args, 6)
  }
  let receipt = publish_repo_sync_manifest_in(conn,
    List.get(args, 3),
    key,
    List.get(args, 4),
    seal,
    proof_files(List.get(args, 7))?)?
  Ok(display(Some(receipt)))
end

fn staged_resolution_in(tx :: borrow PgConn, run :: RepoSyncRun) -> RepoSyncPublicationInput!String do
  set_repo_sync_scope_in(tx, run.key.org_id, run.key.project_id)?
  let rows = Pg.query(tx, "SELECT inventory, resolution, files FROM public.gate_publish_resolution
    WHERE revision = $1::bigint AND project_id = current_setting('bind.project_id')::bigint",
    ["#{run.key.revision}"])?
  case rows do
    [row] ->
      let seal = RepoSyncSeal { inventory_digest: Map.get(row, "inventory"), resolution_digest: Map.get(row, "resolution") }
      Ok(RepoSyncPublicationInput { seal: seal, files: proof_files(Map.get(row, "files"))? })
    _ -> Err("fixture resolution is unavailable")
  end
end

fn staged_resolution(run :: RepoSyncRun) -> RepoSyncPublicationInput!String do
  let pool = Pool.open(Env.get("GATE_APP_DB", ""), 1, 1, 3_000)?
  let result = Repo.transaction(pool, fn(tx :: borrow PgConn) do staged_resolution_in(tx, run) end)
  Pool.close(pool)
  result
end

fn provider_read_in(conn :: borrow PgConn, target :: RepoSyncTarget, deadline :: Int) -> RepoSyncHeadRead!String do
  let budget = (deadline - Monotonic.now_nanos()) / 1_000_000
  let _ = Pg.execute(conn, "INSERT INTO public.gate_publish_reads(project_id, installation_id, repository_id, git_ref, budget)
    VALUES ($1::bigint, $2::bigint, $3::bigint, $4, $5::bigint)",
    ["#{target.project_id}", "#{target.installation_id}", "#{target.repository_id}", target.git_ref, "#{budget}"])?
  let head = case Env.get("GATE_PUBLISH_MODE", "") do
    "hold" ->
      println("provider")
      String.trim(IO.read_line()?)
    "defer" -> return Ok(HeadDeferred(DateTime.to_unix_ms(DateTime.utc_now()) + 1_000))
    "unavailable" -> return Ok(HeadUnavailable)
    "slow" ->
      Timer.sleep(250)
      Env.get("GATE_HEAD", "")
    _ -> Env.get("GATE_HEAD", "")
  end
  Ok(ObservedHead(RepoSyncProviderHead {
    installation_id: target.installation_id,
    repository_id: target.repository_id,
    git_ref: Env.get("GATE_REPLY_REF", target.git_ref),
    sha: head
  }))
end

fn provider_read(target :: RepoSyncTarget, deadline :: Int) -> RepoSyncHeadRead!String do
  let conn = Pg.connect(Env.get("GATE_APP_DB", ""))?
  let result = provider_read_in(conn, target, deadline)
  Pg.close(conn)
  result
end

fn drive_publish(context :: String) -> RepoSyncPublicationResult!String do
  let timeout = number(Env.get("GATE_PROVIDER_MS", "5000"))?
  let config = RepoSyncPublisher {
    database_url: Env.get("GATE_APP_DB", ""),
    provider_timeout_ms: timeout,
    read_resolution: staged_resolution,
    read_head: provider_read
  }
  publish_repo_sync_job(context, config, Monotonic.now_nanos() + 10_000_000_000)
end

fn publication_output(result :: RepoSyncPublicationResult) -> String do
  case result do
    SyncPublished(run) -> display(Some(run))
    SyncReobservationQueued -> "reobservation"
    SyncPublicationObsolete -> "obsolete"
    SyncPublicationHeadUnavailable -> "unavailable"
    SyncPublicationRetryAt(at) -> "retry #{at}"
  end
end

fn run_command(conn :: borrow PgConn, command :: String, args :: List<String>) -> String!String do
  case command do
    "reserve-in-one-transaction" ->
      let target = selected(conn)?
      let context = List.get(args, 2)
      let ticket = reserve_repo_sync_observation_in(conn, context, target)?
      let run = admit_repo_sync_observation_in(conn, context, ticket, List.get(args, 3), 1)?
      Ok(display(run))
    "admit" ->
      let target = selected(conn)?
      let observation = RepoSyncObservation { ticket: number(List.get(args, 3))?, target: target }
      let run = admit_repo_sync_observation_in(conn, List.get(args, 2), observation, List.get(args, 4),
        number(List.get(args, 5))?)?
      Ok(display(run))
    _ ->
      let key = RepoSyncRunKey {
        project_id: number(Env.get("GATE_PROJECT", "1"))?,
        org_id: Env.get("GATE_ORG", "00000000-0000-0000-0000-000000000001"),
        revision: number(List.get(args, 2))?
      }
      case command do
        "lock" -> Ok(display(lock_repo_sync_run_in(conn, key)?))
        "phase" ->
          let run = lock_repo_sync_phase_in(conn, key)?
          let _ = record_file(conn, run, "phase-#{key.revision}.ts")?
          Ok("written")
        "cancel" -> Ok(if cancel_repo_sync_run_in(conn, key)? do "true" else "false" end)
        "receipt" -> Ok(display(read_repo_sync_receipt_in(conn, key)?))
        "publish" -> publish(conn, key, List.get(args, 3))
        "publish-sealed" -> publish_sealed(conn, key, args)
        _ -> Err("unknown fixture command")
      end
  end
end

fn command_in_transaction(conn :: borrow PgConn, command :: String, args :: List<String>) -> String!String do
  Pg.begin(conn)?
  case run_command(conn, command, args) do
    Ok(output) ->
      Pg.commit(conn)?
      Ok(output)
    Err(error) ->
      let _ = Pg.rollback(conn)
      Err(error)
  end
end

fn application(command :: String, args :: List<String>) -> String!String do
  let conn = Pg.connect(Env.get("GATE_APP_DB", ""))?
  let result = case command do
    "reserve" ->
      let observation = reserve(conn, List.get(args, 2))?
      Ok("#{observation.ticket}")
    "observe" -> observe(conn, List.get(args, 2), "hold")
    _ -> command_in_transaction(conn, command, args)
  end
  Pg.close(conn)
  result
end

fn observe_job(context :: String) -> String!String do
  let conn = Pg.connect(Env.get("GATE_APP_DB", ""))?
  let result = observe(conn, context, "fixture")
  Pg.close(conn)
  result
end

fn is_publish_context(context :: String) -> Bool!String do
  let args = Json.object_get(Json.parse(context)?, "args")?
  let phase = Json.as_string(Json.object_get(args, "phase")?)?
  Ok(phase == "publish")
end

fn handle(context :: String) -> String do
  let outcome = if is_publish_context(context) == Ok(true) do
    case drive_publish(context) do
      Ok(SyncPublicationRetryAt(at)) ->
        let delay = at - DateTime.to_unix_ms(DateTime.utc_now())
        json { action: "retry_after", delay_ms: if delay > 0 do delay else 0 end, reason: "fixture deferred" }
      Ok(_) -> json { action: "complete" }
      Err(reason) -> json { action: "fail", reason: reason }
    end
  else
    case observe_job(context) do
      Ok(_) -> json { action: "complete" }
      Err(reason) -> json { action: "fail", reason: reason }
    end
  end
  Json.encode(outcome)
end

fn serve(pool :: PoolHandle) -> String!String do
  Process.install_shutdown_signals()
  let config = Json.parse("""
    {"namespace":"bind-github","queues":{"github":1},"execution":"fresh_process",
     "workers":[{"worker":"repo.sync","version":1}]}
    """)?
  let runner = Jobs.start(pool, config, handle)?
  while !Process.shutdown_requested() do
    Timer.sleep(20)
  end
  let _ = Jobs.stop(runner, 1000)?
  Jobs.join(runner)
end

fn queue(command :: String, args :: List<String>) -> String!String do
  let pool = Pool.open(Env.get("GATE_QUEUE_DB", ""), 1, 4, 5000)?
  let result = case command do
    "migrate" ->
      let _ = Jobs.migrate(pool)?
      Ok("migrated")
    "enqueue" -> Jobs.enqueue(pool, List.get(args, 2), Json.parse(List.get(args, 3))?)
    "enqueue-publish" -> Jobs.enqueue(pool, "bind-github", repo_sync_publish_job(number(List.get(args, 2))?))
    _ -> serve(pool)
  end
  Pool.close(pool)
  result
end

fn main() do
  let args = Env.args()
  let command = List.get(args, 1)
  let result = case command do
    "migrate" -> queue(command, args)
    "enqueue" -> queue(command, args)
    "enqueue-publish" -> queue(command, args)
    "serve" -> queue(command, args)
    "drive-publish" -> case drive_publish(List.get(args, 2)) do
      Ok(outcome) -> Ok(publication_output(outcome))
      Err(error) -> Err(error)
    end
    _ -> application(command, args)
  end
  case result do
    Ok(output) -> println(output)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
