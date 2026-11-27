from Indexing import (
  CheckoutFile,
  CommitInputs,
  CommitKey,
  ExtractedFile,
  IndexWork,
  RepoSyncIndexRequest,
  ResolvedFile,
  index_repo_sync
)
from RepoSyncAttempt import lock_repo_sync_authority_in
from RepoSyncAuthority import RepoSyncTarget, decode_repo_sync_args, resolve_repo_sync_page

fn get_target(conn :: borrow PgConn, target_args :: String) -> RepoSyncTarget!String do
  let args = decode_repo_sync_args(Json.parse(target_args)?)?
  case resolve_repo_sync_page(conn, args, None, 1)? do
    [target] -> Ok(target)
    _ -> Err("fixture expected a target")
  end
end

fn target() -> RepoSyncTarget!String do
  let conn = Pg.connect(Env.get("GATE_TARGET_DB", ""))?
  let result = get_target(conn, Env.get("GATE_TARGET_ARGS", ""))
  Pg.close(conn)
  result
end

fn authorize_fetch(context :: String) -> String!String do
  let selected = target()?
  if Env.get("GATE_BARRIER", "") == "fetch" do
    println("fetch")
    let _ = IO.read_line()?
    ()
  end
  let conn = Pg.connect(Env.get("GATE_APP_DB", ""))?
  let result = Pg.transaction(conn,
    fn(tx :: borrow PgConn) do lock_repo_sync_authority_in(tx, context, selected) end)
  Pg.close(conn)
  Result.map(result, fn _ -> "fetch authorized" end)
end

fn load_inputs(key :: CommitKey, _ :: IndexWork) -> CommitInputs!String do
  let source = Env.get("GATE_SOURCE", "")
  let file = CheckoutFile {
    path: Env.get("GATE_PATH", "log.ts"),
    blob_sha: Env.get("GATE_BLOB", ""),
    size: Bytes.length(Bytes.from_utf8(source))
  }
  if key.commit_sha != Env.get("GATE_SHA", "") do
    return Err("fixture expected exact checkout")
  end
  Ok(CommitInputs { files: [file], reused_file_indexes: [] })
end

fn read_checkout(_ :: CommitKey, _ :: CheckoutFile) -> Bytes!String do
  if Env.get("GATE_BARRIER", "") == "source" do
    println("source")
    let _ = IO.read_line()?
    ()
  end
  Ok(Bytes.from_utf8(Env.get("GATE_SOURCE", "")))
end

fn reconstruct(_ :: CommitKey, files :: List<ExtractedFile>) -> List<ResolvedFile>!String do
  let rows = for file in files do
    let calls = Json.object_get(file.facts, "calls")?
    if Json.array_length(calls)? != 1 do
      return Err("fixture expected one parsed call")
    end
    let payload = Json.parse("""[{"site_id":"177","line":1,"end_line":1,"column":1,
      "symbol":"fixture","logger":"console.info","sink_chain":[],"recognized_by":"bound","level":9,
      "kind":"text","skeleton":[{"lit":"paid"}],"holes":[],"payload_keys":[],"skeleton_hash":"199",
      "completeness":"full","flags":[]}]""")?
    ResolvedFile { path: file.file.path, resolve_hash: "abcd", callsites: payload }
  end
  Ok(rows)
end

fn branch_head(target :: RepoSyncTarget) -> String!String do
  if target.git_ref != Env.get("GATE_REF", "") do
    return Err("fixture expected exact branch")
  end
  if Env.get("GATE_BARRIER", "") == "head" do
    println("head")
    let _ = IO.read_line()?
    ()
  end
  Ok(Env.get("GATE_HEAD", ""))
end

fn index(context :: String) -> ()!String do
  let selected = target()?
  let work = case Env.get("GATE_WORK", "") do
    "resolve" -> IndexWork.Resolve("gate")
    _ -> IndexWork.Publish
  end
  let request = RepoSyncIndexRequest {
    target: selected,
    commit_sha: Env.get("GATE_SHA", ""),
    extractor_version: 2,
    work: work
  }
  index_repo_sync(context, Env.get("GATE_APP_DB", ""), request, Env.get("GATE_PARSER", ""),
    load_inputs, read_checkout, reconstruct, branch_head)
end

fn handle(context :: String) -> String do
  case index(context) do
    Ok(_) -> Json.encode(json { action: "complete" })
    Err(reason) -> Json.encode(json { action: "fail", reason: reason })
  end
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

fn jobs(command :: String, args :: List<String>) -> String!String do
  let pool = Pool.open(Env.get("GATE_QUEUE_DB", ""), 1, 4, 5000)?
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

fn main() do
  let args = Env.args()
  let result = case List.get(args, 1) do
    "authorize-fetch" -> authorize_fetch(List.get(args, 2))
    "index" ->
      Result.map(index(List.get(args, 2)), fn _ -> "indexed" end)
    command -> jobs(command, args)
  end
  case result do
    Ok(message) -> println(message)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
