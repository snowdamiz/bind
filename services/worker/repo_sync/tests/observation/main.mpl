from RepoSyncAuthority import RepoSyncTarget
from RepoSyncDriver import (
  RepoSyncDriveResult, RepoSyncDriver, RepoSyncHeadRead, RepoSyncInventoryHandoff, RepoSyncInventoryWrite,
  RepoSyncProviderHead, observe_repo_sync_job
)
from RepoSyncRun import RepoSyncRun, RepoSyncRunKey

fn number(key :: String, fallback :: Int) -> Int do
  case String.to_int(Env.get(key, "")) do
    Some(value) -> value
    None -> fallback
  end
end

fn await_reply(conn :: borrow PgConn, label :: String, deadline :: Int) -> String!String do
  while Monotonic.now_nanos() < deadline do
    let replies = Pg.query(conn, "SELECT head FROM public.gate_head_replies WHERE label = $1", [label])?
    case replies do
      [reply] -> return Ok(Map.get(reply, "head"))
      _ -> Timer.sleep(10)
    end
  end
  Err("fixture provider deadline elapsed")
end

fn observed(target :: RepoSyncTarget, head :: String) -> RepoSyncHeadRead do
  ObservedHead(RepoSyncProviderHead {
    installation_id: target.installation_id, repository_id: target.repository_id,
    git_ref: Env.get("GATE_REPLY_REF", target.git_ref), sha: head
  })
end

fn read_fixture_in(conn :: borrow PgConn, label :: String, target :: RepoSyncTarget, deadline :: Int) -> RepoSyncHeadRead!String do
  let remaining = (deadline - Monotonic.now_nanos()) / 1_000_000
  let _ = Pg.execute(conn, "INSERT INTO public.gate_head_reads (label, project_id, git_ref, budget_ms)
    VALUES ($1, $2::bigint, $3, $4::bigint)", [label, "#{target.project_id}", target.git_ref, "#{remaining}"])?
  if Env.get("GATE_HOLD_REF", "") == target.git_ref do
    return Ok(observed(target, await_reply(conn, label, deadline)?))
  end
  if Env.get("GATE_DEFER_JOB", "") == label && Env.get("GATE_DEFER_REF", "") == target.git_ref do
    let rows = Pg.query(conn, "SELECT count(*) AS reads FROM public.gate_head_reads WHERE label = $1 AND git_ref = $2",
      [label, target.git_ref])?
    if Map.get(List.head(rows), "reads") == "1" do
      return Ok(HeadDeferred(DateTime.to_unix_ms(DateTime.utc_now()) + 2_000))
    end
  end
  if Env.get("GATE_UNAVAILABLE_REF", "") == target.git_ref do return Ok(HeadUnavailable) end
  if Env.get("GATE_LATE_REF", "") == target.git_ref do Timer.sleep(200) end
  Ok(observed(target, Env.get("GATE_HEAD", "")))
end

fn read_fixture(label :: String, target :: RepoSyncTarget, deadline :: Int) -> RepoSyncHeadRead!String do
  let conn = Pg.connect(Env.get("GATE_APP_DB", ""))?
  let result = read_fixture_in(conn, label, target, deadline)
  Pg.close(conn)
  result
end

fn fixture_inventory_write(intent :: RepoSyncInventoryHandoff) -> RepoSyncInventoryWrite!String do
  let run = intent.run
  let key = run.key
  Ok(RepoSyncInventoryWrite {
    sql: """
      INSERT INTO public.gate_inventory_intents (request_key, revision, project_id, git_ref, head, generation)
      VALUES ($1, $2::bigint, $3::bigint, $4, $5, $6) ON CONFLICT (request_key) DO NOTHING
      """,
    params: [intent.request_key, "#{key.revision}", "#{key.project_id}", run.git_ref, run.head_sha, run.basis.generation]
  })
end

fn drive(context :: String) -> RepoSyncDriveResult!String do
  let body = Json.parse(context)?
  let id = Json.as_string(Json.object_get(body, "id")?)?
  let label = Env.get("GATE_LABEL", id)
  let driver = RepoSyncDriver {
    database_url: Env.get("GATE_APP_DB", ""), extractor_version: 1,
    page_size: number("GATE_PAGE_SIZE", 1), provider_timeout_ms: number("GATE_PROVIDER_MS", 10_000),
    read_head: fn target, deadline -> read_fixture(label, target, deadline) end,
    inventory_write: fixture_inventory_write
  }
  observe_repo_sync_job(context, driver, Monotonic.now_nanos() + 20_000_000_000)
end

fn handle(context :: String) -> String do
  let outcome = case drive(context) do
    Ok(SyncObserved) -> json { action: "complete" }
    Ok(SyncRetryAt(at)) ->
      let left = at - DateTime.to_unix_ms(DateTime.utc_now())
      let delay = if left > 0 do left else 0 end
      json { action: "retry_after", delay_ms: delay, reason: "repo.sync fixture retry" }
    Err(error) -> json { action: "fail", reason: error }
  end
  Json.encode(outcome)
end

fn queue(command :: String, args :: List<String>) -> String!String do
  let pool = Pool.open(Env.get("GATE_QUEUE_DB", ""), 1, 4, 5_000)?
  let result = case command do
    "migrate" ->
      let _ = Jobs.migrate(pool)?
      Ok("migrated")
    "enqueue" -> Jobs.enqueue(pool, List.get(args, 2), Json.parse(List.get(args, 3))?)
    _ -> serve(pool)
  end
  Pool.close(pool)
  result
end

fn serve(pool :: PoolHandle) -> String!String do
  Process.install_shutdown_signals()
  let config = Json.parse("""
    {"namespace":"bind-github","queues":{"github":1},"execution":"fresh_process","poll_ms":20,
     "workers":[{"worker":"repo.sync","version":1}]}
    """)?
  let runner = Jobs.start(pool, config, handle)?
  while !Process.shutdown_requested() do Timer.sleep(20) end
  let _ = Jobs.stop(runner, 1_000)?
  Jobs.join(runner)
end

fn main() do
  let args = Env.args()
  let command = List.get(args, 1)
  let result = if command == "drive" do
    Ok(handle(List.get(args, 2)))
  else
    queue(command, args)
  end
  case result do
    Ok(output) -> println(output)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
