from RepoSyncInventory import (
  RepoSyncInventoryBlob, RepoSyncInventoryEntry, RepoSyncInventoryExclusion,
  RepoSyncInventoryInput, RepoSyncInventoryItem, RepoSyncInventorySeal,
  read_repo_sync_inventory_scope,
  read_repo_sync_inventory_chunk_in, read_repo_sync_inventory_in, read_repo_sync_inventory_page_in,
  record_repo_sync_inventory_page_in, seal_repo_sync_inventory_in
)
from RepoSyncAuthority import RepoSyncBasis, RepoSyncTarget
from RepoSyncDriver import RepoSyncDriver, RepoSyncHeadRead, RepoSyncProviderHead, observe_repo_sync_job
from RepoSyncRun import RepoSyncRunKey, repo_sync_inventory_job

fn number(value :: String) -> Int!String do
  Option.ok_or(String.to_int(value), "fixture expected an integer")
end

fn exclusion(value :: String) -> RepoSyncInventoryExclusion!String do
  case value do
    "ignored_directory" -> Ok(RepoSyncInventoryExclusion.IgnoredDirectory)
    "unsupported_path" -> Ok(RepoSyncInventoryExclusion.UnsupportedPath)
    "non_regular" -> Ok(RepoSyncInventoryExclusion.NonRegular)
    "file_too_large" -> Ok(RepoSyncInventoryExclusion.FileTooLarge)
    "line_too_long" -> Ok(RepoSyncInventoryExclusion.LineTooLong)
    _ -> Err("unknown fixture exclusion")
  end
end

fn entry(row :: Json) -> RepoSyncInventoryInput!String do
  let path = Json.as_string(Json.object_get(row, "path")?)?
  let item = case Json.object_get(row, "reason") do
    Ok(value) -> RepoSyncInventoryItem.Excluded(exclusion(Json.as_string(value)?)?)
    Err(_) ->
      let sha = Json.as_string(Json.object_get(row, "blob_sha")?)?
      let size = Json.as_int(Json.object_get(row, "byte_size")?)?
      RepoSyncInventoryItem.VerifiedBlob(RepoSyncInventoryBlob { sha: sha, byte_size: size })
  end
  Ok(RepoSyncInventoryInput { path: path, item: item })
end

fn display_entries(rows :: List<RepoSyncInventoryEntry>) -> String do
  let values = List.map(rows, fn row -> Json.encode(RepoSyncInventoryEntry.to_json(row)) end)
  "[#{String.join(values, ",")}]"
end

fn apply(conn :: borrow PgConn, key :: RepoSyncRunKey, command :: String,
  args :: List<String>) -> String!String do
  case command do
    "record" ->
      let page = Json.parse(List.get(args, 4))?
      let count = Json.array_length(page)?
      let entries = for index in 0..count do
        entry(Json.array_get(page, index)?)?
      end
      record_repo_sync_inventory_page_in(conn, key, List.get(args, 3), entries)?
      Ok("written")
    "seal" ->
      let seal = seal_repo_sync_inventory_in(conn, key, List.get(args, 3),
        number(List.get(args, 4))?, List.get(args, 5))?
      Ok(Json.encode(RepoSyncInventorySeal.to_json(seal)))
    "read" ->
      case read_repo_sync_inventory_in(conn, key)? do
        None -> Ok("null")
        Some(seal) -> Ok(Json.encode(RepoSyncInventorySeal.to_json(seal)))
      end
    "page" ->
      let rows = read_repo_sync_inventory_page_in(conn, key, List.get(args, 3), number(List.get(args, 4))?)?
      Ok(display_entries(rows))
    "chunk" ->
      let rows = read_repo_sync_inventory_chunk_in(conn, key, List.get(args, 3), number(List.get(args, 4))?)?
      Ok(display_entries(rows))
    _ -> Err("unknown inventory fixture command")
  end
end

fn transaction(conn :: borrow PgConn, key :: RepoSyncRunKey, command :: String,
  args :: List<String>) -> String!String do
  Pg.begin(conn)?
  case apply(conn, key, command, args) do
    Ok(output) ->
      if Env.get("GATE_ROLLBACK", "") == "1" do
        Pg.rollback(conn)?
      else
        Pg.commit(conn)?
      end
      Ok(output)
    Err(error) ->
      let _ = Pg.rollback(conn)
      Err(error)
  end
end

fn checkout(pool :: PoolHandle, context :: String) -> Unit!String do
  let scope = read_repo_sync_inventory_scope(pool, context)?
  let key = scope.key
  let basis = scope.basis
  # The marker stands in for starting checkout I/O.
  Repo.transaction(pool, fn(tx :: borrow PgConn) do
    let _ = Pg.execute(tx, """
      INSERT INTO public.gate_inventory_checkouts (revision, project_id, org_id, installation_id,
        repository_id, git_ref, deletion_epoch, generation, head_sha, extractor_version)
      VALUES ($1::bigint, $2::bigint, $3::uuid, $4::bigint, $5::bigint, $6, $7::bigint, $8, $9, $10::integer)
      """, ["#{key.revision}", "#{key.project_id}", key.org_id, "#{scope.installation_id}",
        "#{scope.repository_id}", scope.git_ref, "#{basis.deletion_epoch}", basis.generation,
        scope.head_sha, "#{scope.extractor_version}"])?
    Ok(())
  end)?
  # The page write reacquires target and Jobs locks from another backend.
  let writer = Pool.open(Env.get("GATE_APP_DB", ""), 1, 1, 3000)?
  let result = Repo.transaction(writer, fn(tx :: borrow PgConn) do
    record_repo_sync_inventory_page_in(tx, key, context, [])
  end)
  Pool.close(writer)
  result
end

fn inventory_attempt(context :: String) -> Unit!String do
  let pool = Pool.open(Env.get("GATE_APP_DB", ""), 1, 1, 3000)?
  let result = checkout(pool, context)
  Pool.close(pool)
  result
end

fn observe(context :: String) -> Unit!String do
  let driver = RepoSyncDriver {
    database_url: Env.get("GATE_APP_DB", ""), extractor_version: 7,
    page_size: 1, provider_timeout_ms: 5_000,
    read_head: fn(target :: RepoSyncTarget, _deadline :: Int) ->
      Ok(RepoSyncHeadRead.ObservedHead(RepoSyncProviderHead {
        installation_id: target.installation_id, repository_id: target.repository_id,
        git_ref: target.git_ref, sha: Env.get("GATE_HEAD", "")
      }))
    end
  }
  let _ = observe_repo_sync_job(context, driver, Monotonic.now_nanos() + 10_000_000_000)?
  Ok(())
end

fn run_attempt(context :: String) -> Unit!String do
  let args = Json.object_get(Json.parse(context)?, "args")?
  case Json.object_get(args, "phase") do
    Ok(_) -> inventory_attempt(context)
    Err(_) -> observe(context)
  end
end

fn handle(context :: String) -> String do
  case run_attempt(context) do
    Ok(_) -> Json.encode(json { action: "complete" })
    Err(error) -> Json.encode(json { action: "fail", reason: error })
  end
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

fn run(command :: String, args :: List<String>) -> String!String do
  if command == "serve" do
    let pool = Pool.open(Env.get("GATE_QUEUE_DB", ""), 1, 4, 5_000)?
    let result = serve(pool)
    Pool.close(pool)
    return result
  end
  if command == "scope" do
    inventory_attempt(List.get(args, 2))?
    return Ok("authorized")
  end
  let revision = number(List.get(args, 2))?
  if command == "enqueue" do
    let pool = Pool.open(Env.get("GATE_QUEUE_DB", ""), 1, 1, 5000)?
    let result = Jobs.enqueue(pool, List.get(args, 3), repo_sync_inventory_job(revision))
    Pool.close(pool)
    return result
  end
  let key = RepoSyncRunKey {
    revision: revision,
    project_id: number(Env.get("GATE_PROJECT", "1"))?,
    org_id: Env.get("GATE_ORG", "00000000-0000-0000-0000-000000000001")
  }
  let conn = Pg.connect(Env.get("GATE_APP_DB", ""))?
  let result = transaction(conn, key, command, args)
  Pg.close(conn)
  result
end

fn main() do
  let args = Env.args()
  case run(List.get(args, 1), args) do
    Ok(output) -> println(output)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
