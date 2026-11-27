from Indexing import (
  CommitKey,
  CheckoutFile,
  CommitInputs,
  ExtractedFile,
  ResolvedFile,
  IndexWork,
  enqueue_index,
  handle_index,
  handle_index_with_parsers,
  runner_config
)
from MixedFixture import mixed_js, mixed_swift

fn namespace() -> String do
  "indexing_fixture"
end

fn checkout(key :: CommitKey) -> String do
  Env.get("CHECKOUT_ROOT", "") <> "/#{key.repo_id}/" <> key.commit_sha
end

fn fixture_file(row :: Json) -> CheckoutFile!String do
  Ok(CheckoutFile {
    path: Json.as_string(Json.object_get(row, "path")?)?,
    blob_sha: Json.as_string(Json.object_get(row, "blob_sha")?)?,
    size: Json.as_int(Json.object_get(row, "size")?)?
  })
end

fn load_inputs(key :: CommitKey, work :: IndexWork) -> CommitInputs!String do
  let inventory = case work do
    Extract(chunk) | Resolve(chunk) -> "inventory-#{chunk}.json"
    Publish -> "inventory.json"
  end
  let records = Json.parse(File.read(checkout(key) <> "/" <> inventory)?)?
  let files = Json.object_get(records, "files")?
  let reused = Json.object_get(records, "reused")?
  let count = Json.array_length(files)?
  let id_count = Json.array_length(reused)?
  let entries = for i in 0..count do
    fixture_file(Json.array_get(files, i)?)?
  end
  let ids = for i in 0..id_count do
    Json.as_int(Json.array_get(reused, i)?)?
  end
  Ok(CommitInputs { files: entries, reused_file_indexes: ids })
end

fn read_checkout(key :: CommitKey, file :: CheckoutFile) -> Bytes!String do
  File.read_bytes(checkout(key) <> "/" <> file.path, 0, 65536)
end

fn resolve(file :: ExtractedFile) -> ResolvedFile!String do
  let calls = Json.object_get(file.facts, "calls")?
  if Json.array_length(calls)? != 1 do
    return Err("fixture expected one extracted call")
  end
  let item = Json.array_get(calls, 0)?
  let callee = Json.object_get(item, "callee")?
  let logger = Json.as_string(Json.object_get(callee, "text")?)?
  if logger != "console.info" do
    return Err("unexpected fixture callee")
  end
  let span = Json.object_get(item, "span")?
  let line = Json.as_int(Json.object_get(span, "line")?)?
  let column = Json.as_int(Json.object_get(span, "column")?)?
  let payload = Json.parse("""[{"site_id":"18446744073709551615","line":#{line},"end_line":#{line},"column":#{column},
    "symbol":"fixture","logger":"console.info","sink_chain":[],"recognized_by":"bound","level":9,
    "kind":"text","skeleton":[{"lit":"paid"}],"holes":[],"payload_keys":[],"skeleton_hash":"9223372036854775808",
    "completeness":"full","flags":[]}]""")?
  Ok(ResolvedFile { path: file.file.path, resolve_hash: "abcd", callsites: payload })
end

fn reconstruct(key :: CommitKey, files :: List<ExtractedFile>) -> List<ResolvedFile>!String do
  let resolved = for file in files do
    case file.file.path do
      "mixed.ts" -> mixed_js(file, read_checkout(key, file.file)?, key.extractor_version)?
      "mixed.swift" -> mixed_swift(file, key.extractor_version)?
      _ -> resolve(file)?
    end
  end
  Ok(resolved)
end

fn handle(context :: String) -> String do
  let database = Env.get("APP_DATABASE_URL", "")
  let legacy = Env.get("PARSER_EXE", "")
  let current = Env.get("PARSER_EXE_V2", "")
  if current == "" do
    handle_index(context, database, legacy, load_inputs, read_checkout, reconstruct)
  else
    handle_index_with_parsers(context,
      database,
      Map.from_list([(1, legacy), (2, current)]),
      load_inputs,
      read_checkout,
      reconstruct)
  end
end

fn serve(pool :: PoolHandle, legacy_only :: Bool) -> String!String do
  Process.install_shutdown_signals()
  let config = if legacy_only do
    Json.parse("""
      {"namespace":"indexing_fixture","queues":{"indexing":1},"execution":"fresh_process",
       "workers":[{"worker":"index.extract","version":1},{"worker":"index.resolve","version":1}]}
      """)?
  else
    runner_config(namespace(), 1)?
  end
  let runner = Jobs.start(pool, config, handle)?
  let _ = File.write(Env.get("RUNNER_READY", ""), "ready")?
  while !Process.shutdown_requested() do
    Timer.sleep(20)
  end
  let _ = Jobs.stop(runner, 1000)?
  Jobs.join(runner)
end

fn command(pool :: PoolHandle, args :: List<String>) -> String!String do
  case List.get(args, 1) do
    "migrate" ->
      let _ = Jobs.migrate(pool)?
      Ok("{}")
    "serve" -> serve(pool, false)
    "serve-v1" -> serve(pool, true)
    "control" -> Jobs.control(pool, namespace(), List.get(args, 2))
    "enqueue" ->
      let sha = List.get(args, 2)
      let version = if List.length(args) > 6 do
        case String.to_int(List.get(args, 6)) do
          Some(value) -> value
          None -> return Err("fixture expected an integer version")
        end
      else
        1
      end
      let work = case List.get(args, 4) do
        "extract" -> Extract(List.get(args, 5))
        "resolve" -> Resolve(List.get(args, 5))
        _ -> Publish
      end
      enqueue_index(pool,
        namespace(),
        CommitKey { project_id: 1, repo_id: 101, commit_sha: sha, extractor_version: version },
        work,
        List.get(args, 3))
    _ -> Err("fixture command required")
  end
end

fn run() -> String!String do
  let pool = Pool.open(Env.get("QUEUE_DATABASE_URL", ""), 1, 4, 5000)?
  let result = command(pool, Env.args())
  Pool.close(pool)
  result
end

fn main() do
  case run() do
    Ok(result) -> println(result)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
