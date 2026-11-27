from Indexing import (
  CheckoutFile, RepoSyncExtractChunk, RepoSyncExtractReceipt, extract_repo_sync_chunk,
  read_repo_sync_extract_receipt_in, repo_sync_extract_job
)
from RepoSyncInventory import RepoSyncInventoryScope
from RepoSyncRun import RepoSyncRunKey

fn number(value :: String) -> Int!String do
  Option.ok_or(String.to_int(value), "fixture expected an integer")
end

fn read_bytes(path :: String, remaining :: Int, bytes :: Bytes) -> Bytes!String do
  if remaining == 0 do
    return Ok(bytes)
  end
  let count = if remaining < 65536 do remaining else 65536 end
  let chunk = File.read_bytes(path, Bytes.length(bytes), count)?
  if Bytes.length(chunk) == 0 do
    return Ok(bytes)
  end
  read_bytes(path, remaining - Bytes.length(chunk), Bytes.concat(bytes, chunk)?)
end

fn extract(context :: String) -> RepoSyncExtractReceipt!String do
  let parser = Env.get("GATE_PARSER", "")
  extract_repo_sync_chunk(context, Env.get("GATE_APP_DB", ""), Map.from_list([(1, parser), (2, parser)]),
    fn(scope :: RepoSyncInventoryScope, file :: CheckoutFile) do
      if scope.head_sha != Env.get("GATE_HEAD", "")
        || "#{scope.key.project_id}" != Env.get("GATE_PROJECT", "1") do
        return Err("fixture expected the admitted checkout scope")
      end
      println("checkout #{file.path}")
      if Env.get("GATE_PAUSE_READ", "") == "1" do
        if IO.read_line()? == "" do
          return Err("fixture did not release the checkout read")
        end
      end
      let root = Env.get("GATE_CHECKOUT", "")
      read_bytes("#{root}/#{scope.head_sha}/#{file.path}", file.size + 1, Bytes.from_utf8(""))
    end)
end

fn handle(context :: String) -> String do
  case extract(context) do
    Ok(_) -> Json.encode(json { action: "complete" })
    Err(reason) -> Json.encode(json { action: "fail", reason: reason })
  end
end

fn serve(pool :: PoolHandle) -> String!String do
  Process.install_shutdown_signals()
  let config = Json.parse("""
    {"namespace":"bind-github","queues":{"github":32},"execution":"fresh_process",
     "workers":[{"worker":"repo.sync","version":1}]}
    """)?
  let runner = Jobs.start(pool, config, handle)?
  while !Process.shutdown_requested() do
    Timer.sleep(20)
  end
  let _ = Jobs.stop(runner, 1000)?
  Jobs.join(runner)
end

fn read_receipt(revision :: Int, digest :: String, chunk :: Int) -> String!String do
  let key = RepoSyncRunKey {
    revision: revision,
    project_id: number(Env.get("GATE_PROJECT", "1"))?,
    org_id: Env.get("GATE_ORG", "")
  }
  let pool = Pool.open(Env.get("GATE_APP_DB", ""), 1, 1, 3000)?
  let result = Repo.transaction(pool, fn(tx :: borrow PgConn) do
    read_repo_sync_extract_receipt_in(tx, key, digest, chunk)
  end)
  Pool.close(pool)
  case result? do
    Some(receipt) -> Ok(Json.encode(RepoSyncExtractReceipt.to_json(receipt)))
    None -> Ok("null")
  end
end

fn dispatch(args :: List<String>) -> String!String do
  let command = List.get(args, 1)
  case command do
    "spec" ->
      let job = repo_sync_extract_job(RepoSyncExtractChunk {
        revision: number(List.get(args, 2))?, inventory_digest: List.get(args, 3),
        chunk_no: number(List.get(args, 4))?
      })
      Ok(Json.encode(job))
    "extract" ->
      let receipt = extract(List.get(args, 2))?
      Ok(Json.encode(RepoSyncExtractReceipt.to_json(receipt)))
    "receipt" -> read_receipt(number(List.get(args, 2))?, List.get(args, 3), number(List.get(args, 4))?)
    _ ->
      let pool = Pool.open(Env.get("GATE_QUEUE_DB", ""), 1, 4, 5000)?
      let result = serve(pool)
      Pool.close(pool)
      result
  end
end

fn main() do
  case dispatch(Env.args()) do
    Ok(message) -> println(message)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
