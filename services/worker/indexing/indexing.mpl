from Launcher import launch_parser
from GitBlob import matches_git_blob
from RepoSyncAttempt import (
  lock_repo_sync_authority_in,
  lock_repo_sync_lease_in,
  set_repo_sync_scope_in,
  validate_repo_sync_job_target
)
from RepoSyncAuthority import RepoSyncBasis, RepoSyncTarget
from RepoSyncInventory import RepoSyncInventoryScope, read_repo_sync_inventory_chunk_in
from RepoSyncRun import RepoSyncRunKey

pub struct CommitKey do
  project_id :: Int
  repo_id :: Int
  commit_sha :: String
  extractor_version :: Int
end

pub struct CheckoutFile do
  path :: String
  blob_sha :: String
  size :: Int
end

pub struct CommitInputs do
  files :: List<CheckoutFile>
  reused_file_indexes :: List<Int>
end

pub struct ExtractedFile do
  file :: CheckoutFile
  language :: String
  facts :: Json
end

pub struct ResolvedFile do
  path :: String
  resolve_hash :: String
  callsites :: Json
end

pub type IndexWork do
  Extract(String)
  Resolve(String)
  Publish
end

pub struct RepoSyncIndexRequest do
  target :: RepoSyncTarget
  commit_sha :: String
  extractor_version :: Int
  work :: IndexWork
end

pub struct RepoSyncExtractChunk do
  revision :: Int
  inventory_digest :: String
  chunk_no :: Int
end

pub struct RepoSyncExtractReceipt do
  revision :: Int
  inventory_digest :: String
  chunk_no :: Int
  job_id :: String
  effect_key :: String
  byte_size :: Int
  facts_count :: Int
  poison_count :: Int
  excluded_count :: Int
  outcome_digest :: String
end deriving(Row, Json)

struct ExtractScopeRow do
  revision :: Int
  project_id :: Int
  org_id :: String
  installation_id :: Int
  repository_id :: Int
  git_ref :: String
  deletion_epoch :: Int
  generation :: String
  head_sha :: String
  extractor_version :: Int
  inventory_digest :: String
  chunk_no :: Int
end deriving(Row)

type RepoSyncIndexAuthority do
  TargetClaim(RepoSyncTarget, String)
  ChunkClaim(RepoSyncRunKey, String)
end

struct IndexAttempt do
  commit :: CommitKey
  work :: IndexWork
  run_id :: String
  attempt :: Int
  extraction_deadline :: Int
  repo_sync :: Option<RepoSyncIndexAuthority>
end

struct BlobKey do
  sha :: String
  language :: String
end

struct FactsSchema do
  js_family :: Int
  swift :: Int
end

fn facts_schema(indexer_version :: Int) -> FactsSchema!String do
  case indexer_version do
    1 -> Ok(FactsSchema { js_family: 1, swift: 1 })
    2 -> Ok(FactsSchema { js_family: 1, swift: 2 })
    _ -> Err("unsupported indexer version")
  end
end

pub fn runner_config(namespace :: String, concurrency :: Int) -> Json!String do
  let workers = Json.parse("""
    [{"worker":"index.extract","version":1},{"worker":"index.resolve","version":1},
     {"worker":"index.extract","version":2},{"worker":"index.resolve","version":2}]
    """)?
  Ok(json {
    namespace: namespace,
    queues: json { indexing: concurrency },
    workers: workers,
    execution: "fresh_process"
  })
end

## Enqueue in bind-github after the revision's inventory seal has committed.
pub fn repo_sync_extract_job(chunk :: RepoSyncExtractChunk) -> Json do
  json {
    worker: "repo.sync", queue: "github", version: 1,
    request_key: "repo.sync.extract.v1/#{chunk.revision}/#{chunk.chunk_no}",
    timeout_ms: 60000,
    max_attempts: 5,
    args: json {
      phase: "extract", revision: chunk.revision, inventory_digest: chunk.inventory_digest, chunk_no: chunk.chunk_no
    }
  }
end

pub fn enqueue_index(pool :: PoolHandle,
  namespace :: String,
  key :: CommitKey,
  work :: IndexWork,
  request_key :: String) -> String!String do
  let _ = check_commit(key)?
  let (worker, mode, chunk) = case work do
    Extract(id) -> ("index.extract", "chunk", id)
    Resolve(id) -> ("index.resolve", "chunk", id)
    Publish -> ("index.resolve", "publish", "")
  end
  let _ = decode_work(worker, mode, chunk)?
  if request_key == "" do
    return Err("indexing enqueue requires a stable request key")
  end
  Jobs.enqueue(pool,
    namespace,
    json {
      worker: worker,
      version: key.extractor_version,
      queue: "indexing",
      request_key: request_key,
      timeout_ms: 60000,
      max_attempts: 5,
      args: json {
        project_id: key.project_id,
        repo_id: key.repo_id,
        commit_sha: key.commit_sha,
        extractor_version: key.extractor_version,
        mode: mode,
        chunk: chunk
      }
    })
end

fn check_commit(key :: CommitKey) -> ()!String do
  if key.project_id <= 0 || key.repo_id <= 0 || !git_sha(key.commit_sha) do
    return Err("invalid indexing commit key")
  end
  let _ = facts_schema(key.extractor_version)?
  Ok(())
end

fn decode_work(worker :: String, mode :: String, chunk :: String) -> IndexWork!String do
  if mode == "chunk" && chunk != "" && String.length(chunk) <= 200 do
    case worker do
      "index.extract" -> Ok(Extract(chunk))
      "index.resolve" -> Ok(Resolve(chunk))
      _ -> Err("unsupported indexing worker")
    end
  else if worker == "index.resolve" && mode == "publish" && chunk == "" do
    Ok(Publish)
  else
    Err("invalid indexing work selector")
  end
end

fn decode_attempt(context :: String, extraction_deadline :: Int) -> IndexAttempt!String do
  let body = Json.parse(context)?
  let worker = Json.as_string(Json.object_get(body, "worker")?)?
  let version = Json.as_int(Json.object_get(body, "version")?)?
  let args = Json.object_get(body, "args")?
  let work = decode_work(worker,
    Json.as_string(Json.object_get(args, "mode")?)?,
    Json.as_string(Json.object_get(args, "chunk")?)?)?
  let key = CommitKey {
    project_id: Json.as_int(Json.object_get(args, "project_id")?)?,
    repo_id: Json.as_int(Json.object_get(args, "repo_id")?)?,
    commit_sha: Json.as_string(Json.object_get(args, "commit_sha")?)?,
    extractor_version: Json.as_int(Json.object_get(args, "extractor_version")?)?
  }
  let _ = check_commit(key)?
  if version != key.extractor_version do
    return Err("job version does not match its indexer version")
  end
  let run_id = Json.as_string(Json.object_get(body, "effect_key")?)?
  let attempt = Json.as_int(Json.object_get(body, "attempt")?)?
  if run_id == "" || attempt < 1 || attempt > 2147483647 do
    return Err("invalid indexing attempt identity")
  end
  Ok(IndexAttempt {
    commit: key,
    work: work,
    run_id: run_id,
    attempt: attempt,
    extraction_deadline: extraction_deadline,
    repo_sync: None
  })
end

fn decode_repo_sync_attempt(context :: String,
  request :: RepoSyncIndexRequest,
  extraction_deadline :: Int) -> IndexAttempt!String do
  let body = Json.parse(context)?
  let target = request.target
  validate_repo_sync_job_target(body, target)?
  let key = CommitKey {
    project_id: target.project_id,
    repo_id: target.repository_id,
    commit_sha: request.commit_sha,
    extractor_version: request.extractor_version
  }
  let _ = check_commit(key)?
  let run_id = Json.as_string(Json.object_get(body, "effect_key")?)?
  let attempt = Json.as_int(Json.object_get(body, "attempt")?)?
  if run_id == "" || attempt < 1 || attempt > 2147483647 do
    return Err("invalid repo.sync attempt identity")
  end
  Ok(IndexAttempt {
    commit: key,
    work: request.work,
    run_id: run_id,
    attempt: attempt,
    extraction_deadline: extraction_deadline,
    repo_sync: Some(TargetClaim(target, context))
  })
end

fn git_sha(value :: String) -> Bool do
  if String.length(value) != 40 do
    return false
  end
  case Bytes.from_hex(value) do
    Ok(bytes) -> Bytes.to_hex(bytes) == value
    Err(_) -> false
  end
end

fn valid_parts(parts :: List<String>) -> Bool do
  !List.any(parts, fn part -> part == "" || part == "." || part == ".." end)
end

fn drive_path(path :: String) -> Bool do
  case Bytes.to_list(Bytes.from_utf8(path)) do
    letter :: 58 :: _ -> (letter >= 65 && letter <= 90) || (letter >= 97 && letter <= 122)
    _ -> false
  end
end

fn ignored_directory(part :: String) -> Bool do
  List.contains([
      "node_modules",
      "dist",
      "build",
      ".build",
      "Pods",
      "Carthage",
      "DerivedData",
      "vendor"
    ],
    part)
end

fn language(path :: String) -> String do
  let parts = String.split(path, "/")
  let directories = List.take(parts, List.length(parts) - 1)
  let leaf = List.last(parts)
  if !String.contains(leaf, ".") || List.any(directories, ignored_directory) do
    return ""
  end
  case List.last(String.split(leaf, ".")) do
    "ts" | "mts" | "cts" -> "ts"
    "js" | "mjs" | "cjs" -> "js"
    "tsx" -> "tsx"
    "jsx" -> "jsx"
    "swift" -> "swift"
    _ -> ""
  end
end

fn validate_files(files :: List<CheckoutFile>, seen :: Set<String>, total :: Int) -> ()!String do
  case files do
    [] -> Ok(())
    file :: rest ->
      if file.size < 0
        || !git_sha(file.blob_sha)
        || String.length(file.path) > 4096
        || String.contains(file.path, "\\")
        || drive_path(file.path)
        || !valid_parts(String.split(file.path, "/"))
        || Set.contains(seen, file.path) do
        return Err("invalid or duplicate checkout file")
      end
      let size = if language(file.path) == "" || file.size > 524288 do
        0
      else
        file.size
      end
      if total + size > 20971520 do
        return Err("index chunk exceeds 20 MiB")
      end
      validate_files(rest, Set.add(seen, file.path), total + size)
  end
end

fn project_scope(conn :: borrow PgConn, key :: CommitKey) -> ()!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, false)", ["#{key.project_id}"])?
  let _ = Pg.execute(conn, "SET statement_timeout = '5s'", [])?
  let rows = Pg.query(conn,
    "SELECT 1 FROM public.project_repositories WHERE project_id = $1::bigint AND repo_id = $2::bigint",
    ["#{key.project_id}", "#{key.repo_id}"])?
  if List.length(rows) != 1 do
    return Err("repository link unavailable")
  end
  Ok(())
end

fn lock_index_authority(tx :: borrow PgConn,
  authority :: Option<RepoSyncIndexAuthority>) -> ()!String do
  case authority do
    None -> Ok(())
    Some(TargetClaim(target, context)) -> lock_repo_sync_authority_in(tx, context, target)
    Some(ChunkClaim(key, context)) ->
      set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
      let _ = Pg.query(tx, "SELECT 1 FROM public.repo_sync_lock_extract_chunk($1::jsonb)", [context])?
      Ok(())
  end
end

fn recheck_index_lease(tx :: borrow PgConn,
  authority :: Option<RepoSyncIndexAuthority>) -> ()!String do
  case authority do
    Some(TargetClaim(_, context)) | Some(ChunkClaim(_, context)) -> lock_repo_sync_lease_in(tx, context)
    None -> Ok(())
  end
end

fn insert_blob(conn :: borrow PgConn,
  authority :: Option<RepoSyncIndexAuthority>,
  sql :: String,
  params :: List<String>) -> ()!String do
  case authority do
    None ->
      let _ = Pg.execute(conn, sql, params)?
      Ok(())
    Some(_) ->
      Pg.transaction(conn, fn(tx :: borrow PgConn) do
        let _ = lock_index_authority(tx, authority)?
        let _ = Pg.execute(tx, sql, params)?
        recheck_index_lease(tx, authority)
      end)
  end
end

fn blob_params(key :: CommitKey, blob :: BlobKey) -> List<String> do
  ["#{key.project_id}", "#{key.repo_id}", blob.sha, "#{key.extractor_version}", blob.language]
end

fn blob_where() -> String do
  "project_id = $1::bigint AND repo_id = $2::bigint AND blob_sha = $3::public.repo_git_sha
    AND extractor_version = $4::integer AND language = $5"
end

fn record_facts(conn :: borrow PgConn,
  job :: IndexAttempt,
  blob :: BlobKey,
  status :: String,
  payload :: String) -> ()!String do
  insert_blob(conn, job.repo_sync,
    "INSERT INTO public.index_blob_facts (project_id, repo_id, blob_sha, extractor_version, language, status, facts)
    VALUES ($1::bigint, $2::bigint, $3::public.repo_git_sha, $4::integer, $5, $6, NULLIF($7, 'null')::jsonb)",
    blob_params(job.commit, blob) ++ [status, payload])
end

fn parse_event(conn :: borrow PgConn,
  job :: IndexAttempt,
  blob :: BlobKey,
  event :: String) -> ()!String do
  insert_blob(conn, job.repo_sync,
    "INSERT INTO public.index_blob_parse_events
    (project_id, repo_id, blob_sha, extractor_version, language, commit_sha, run_id, attempt, event)
    VALUES ($1::bigint, $2::bigint, $3::public.repo_git_sha, $4::integer, $5,
      $6::public.repo_git_sha, $7, $8::integer, $9)",
    blob_params(job.commit, blob) ++ [job.commit.commit_sha, job.run_id, "#{job.attempt}", event])
end

fn decode_facts(payload :: String, key :: CommitKey, blob :: BlobKey) -> Json!String do
  let schema = facts_schema(key.extractor_version)?
  let expected = if blob.language == "swift" do
    schema.swift
  else
    schema.js_family
  end
  let facts = Json.parse(payload)?
  let version = Json.as_int(Json.object_get(facts, "extractor_version")?)?
  let tag = Json.as_string(Json.object_get(facts, "language")?)?
  if version != expected || tag != blob.language do
    return Err("FILE_FACTS_SCHEMA_MISMATCH")
  end
  let _ = Json.array_length(Json.object_get(facts, "calls")?)?
  Ok(facts)
end

fn parse_file(conn :: borrow PgConn,
  job :: IndexAttempt,
  blob :: BlobKey,
  executable :: String,
  file :: CheckoutFile,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String) -> Option<Json>!String do
  if executable == "" do
    return Err("indexer version has no parser executable")
  end
  let source = read_checkout(job.commit, file)?
  if Bytes.length(source) != file.size do
    return Err("checkout source length does not match its inventory")
  end
  if Monotonic.now_nanos() >= job.extraction_deadline do
    return Err("index attempt reached its extraction budget")
  end
  let _ = parse_event(conn, job, blob, "started")?
  let result = case launch_parser(executable, blob.language, source) do
    Ok(output) -> Bytes.to_utf8(output)
    Err(error) -> Err(error)
  end
  case result do
    Ok("null") ->
      let _ = record_facts(conn, job, blob, "excluded", "null")?
      Ok(None)
    Ok(payload) ->
      case decode_facts(payload, job.commit, blob) do
        Ok(facts) ->
          let _ = record_facts(conn, job, blob, "facts", payload)?
          Ok(Some(facts))
        Err(error) ->
          let _ = parse_event(conn, job, blob, "released")?
          Err(error)
      end
    Err(error) ->
      if error != "PARSER_CRASH" && error != "PARSER_TIMEOUT" do
        let _ = parse_event(conn, job, blob, "released")?
        ()
      end
      Err(error)
  end
end

type BlobWork do
  CachedFacts(Json)
  CachedTerminal
  RecordPoison
  UnfinishedParse
  ParseSource
end

fn blob_work(conn :: borrow PgConn, job :: IndexAttempt, blob :: BlobKey) -> BlobWork!String do
  let rows = Pg.query(conn,
    "SELECT status, facts::text AS payload FROM public.index_blob_facts WHERE " <> blob_where(),
    blob_params(job.commit, blob))?
  case rows do
    [row] ->
      if Map.get(row, "status") == "facts" do
        Ok(CachedFacts(decode_facts(Map.get(row, "payload"), job.commit, blob)?))
      else
        Ok(CachedTerminal)
      end
    _ ->
      let params = blob_params(job.commit, blob) ++ [job.commit.commit_sha, job.run_id, "#{job.attempt}"]
      let counts = Pg.query(conn,
        "SELECT count(*) FILTER (WHERE started.commit_sha = $6::public.repo_git_sha)::text AS same_commit,
        count(*) FILTER (WHERE started.run_id = $7 AND started.attempt = $8::integer)::text AS same_claim,
        count(*) FILTER (WHERE started.run_id <> $7 OR started.attempt <> $8::integer)::text AS previous,
        count(*)::text AS total
        FROM (SELECT commit_sha, run_id, attempt, event FROM public.index_blob_parse_events WHERE "
          <> blob_where()
          <> ") AS started
        LEFT JOIN (SELECT run_id, attempt, event FROM public.index_blob_parse_events WHERE "
          <> blob_where()
          <> ") AS released
          ON (released.run_id, released.attempt, released.event) = (started.run_id, started.attempt, 'released')
        WHERE started.event = 'started' AND released.run_id IS NULL",
        params)?
      let counts = List.head(counts)
      let (own, failures) = case job.repo_sync do
        Some(ChunkClaim(_, _)) -> (Map.get(counts, "same_claim"), Map.get(counts, "previous"))
        _ -> (Map.get(counts, "same_commit"), Map.get(counts, "total"))
      end
      case String.to_int(failures) do
        Some(total) ->
          if total >= 2 do
            return Ok(RecordPoison)
          end
          if own != "0" do
            return Ok(UnfinishedParse)
          end
          Ok(ParseSource)
        None -> Err("invalid parse ledger count")
      end
  end
end

fn cached_or_parse(conn :: borrow PgConn,
  job :: IndexAttempt,
  blob :: BlobKey,
  executable :: String,
  file :: CheckoutFile,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String) -> Option<Json>!String do
  case blob_work(conn, job, blob)? do
    CachedFacts(facts) -> Ok(Some(facts))
    CachedTerminal -> Ok(None)
    RecordPoison ->
      let _ = record_facts(conn, job, blob, "poison", "null")?
      Ok(None)
    UnfinishedParse ->
      case job.repo_sync do
        Some(ChunkClaim(_, _)) -> Err("repo.sync extract claim has an unfinished parse marker")
        _ -> Ok(None)
      end
    ParseSource -> parse_file(conn, job, blob, executable, file, read_checkout)
  end
end

fn read_sealed_source(conn :: borrow PgConn, job :: IndexAttempt, file :: CheckoutFile,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String) -> Bytes!String do
  Pg.transaction(conn, fn(tx :: borrow PgConn) do lock_index_authority(tx, job.repo_sync) end)?
  let source = read_checkout(job.commit, file)?
  if Bytes.length(source) != file.size || !matches_git_blob(source, file.blob_sha) do
    return Err("checkout bytes do not match the sealed Git blob and size")
  end
  Ok(source)
end

fn extract_file(conn :: borrow PgConn,
  job :: IndexAttempt,
  file :: CheckoutFile,
  tag :: String,
  executable :: String,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String) -> Option<Json>!String do
  let blob = BlobKey { sha: file.blob_sha, language: tag }
  let source_reader = case job.repo_sync do
    Some(ChunkClaim(_, _)) ->
      case blob_work(conn, job, blob)? do
        CachedFacts(facts) -> return Ok(Some(facts))
        CachedTerminal -> return Ok(None)
        ParseSource ->
          let source = read_sealed_source(conn, job, file, read_checkout)?
          fn(_key :: CommitKey, _file :: CheckoutFile) do Ok(source) end
        _ ->
          fn(_key :: CommitKey, _file :: CheckoutFile) do
            Err("repo.sync blob state changed before the parser acquired its lock")
          end
      end
    _ -> read_checkout
  end
  let lock = String.join(blob_params(job.commit, blob), "/")
  let rows = Pg.query(conn,
    "SELECT pg_try_advisory_lock(hashtextextended($1, 958432))::text AS locked",
    [lock])?
  if Map.get(List.head(rows), "locked") != "true" do
    return Err("blob is being indexed by another attempt")
  end
  let result = cached_or_parse(conn, job, blob, executable, file, source_reader)
  let _ = Pg.query(conn, "SELECT pg_advisory_unlock(hashtextextended($1, 958432))", [lock])?
  result
end

fn extract_files(conn :: borrow PgConn,
  job :: IndexAttempt,
  files :: List<CheckoutFile>,
  executable :: String,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String,
  collected :: List<ExtractedFile>) -> List<ExtractedFile>!String do
  case files do
    [] -> Ok(collected)
    file :: rest ->
      let tag = language(file.path)
      if tag == "" || file.size > 524288 do
        return extract_files(conn, job, rest, executable, read_checkout, collected)
      end
      if Monotonic.now_nanos() >= job.extraction_deadline do
        return Err("index attempt reached its extraction budget")
      end
      let next = case extract_file(conn, job, file, tag, executable, read_checkout)? do
        None -> collected
        Some(facts) ->
          case job.work do
            Extract(_) -> collected
            _ -> List.append(collected, ExtractedFile { file: file, language: tag, facts: facts })
          end
      end
      extract_files(conn, job, rest, executable, read_checkout, next)
  end
end

fn snapshot_params(key :: CommitKey) -> List<String> do
  ["#{key.project_id}", "#{key.repo_id}", key.commit_sha, "#{key.extractor_version}"]
end

fn snapshot_where() -> String do
  " WHERE project_id = $1::bigint AND repo_id = $2::bigint AND commit_sha = $3::public.repo_git_sha
    AND extractor_version = $4::integer"
end

fn record_index(conn :: borrow PgConn,
  key :: CommitKey,
  extracted :: ExtractedFile,
  resolved :: ResolvedFile) -> Int!String do
  let _ = Json.array_length(resolved.callsites)?
  let file = extracted.file
  if file.path != resolved.path do
    return Err("reconstruction file order does not match the extraction input")
  end
  let rows = Pg.query(conn,
    "SELECT public.record_repo_file_index($1::bigint, $2::bigint, $3::public.repo_relative_path,
    $4::public.repo_git_sha, decode($5, 'hex'), $6::integer, $7, $8::jsonb)::text AS id",
    [
      "#{key.project_id}",
      "#{key.repo_id}",
      file.path,
      file.blob_sha,
      resolved.resolve_hash,
      "#{key.extractor_version}",
      extracted.language,
      Json.encode(resolved.callsites)
    ])?
  case String.to_int(Map.get(List.head(rows), "id")) do
    Some(id) -> Ok(id)
    None -> Err("invalid file index receipt")
  end
end

fn record_manifest(conn :: borrow PgConn, key :: CommitKey, ids :: List<Int>) -> ()!String do
  let params = snapshot_params(key) ++ ["{" <> String.join(List.map(ids, String.from), ",") <> "}"]
  let ordered = "ARRAY(SELECT id FROM unnest($5::bigint[]) AS files(id) ORDER BY id)"
  let _ = Pg.execute(conn,
    "INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
    VALUES ($1::bigint, $2::bigint, $3::public.repo_git_sha, $4::integer, "
      <> ordered
      <> ")
    ON CONFLICT DO NOTHING",
    params)?
  let rows = Pg.query(conn,
    "SELECT (file_index_ids = "
      <> ordered
      <> ")::text AS matches
    FROM public.repo_snapshots"
      <> snapshot_where(),
    params)?
  if List.length(rows) != 1 || Map.get(List.head(rows), "matches") != "true" do
    return Err("index manifest conflicts with an existing commit")
  end
  Ok(())
end

fn write_indexes(conn :: borrow PgConn,
  key :: CommitKey,
  extracted :: List<ExtractedFile>,
  resolved :: List<ResolvedFile>) -> List<Int>!String do
  if List.length(extracted) != List.length(resolved) do
    return Err("reconstruction must resolve each extracted file")
  end
  let ids = for index in 0..List.length(extracted) do
    record_index(conn, key, List.get(extracted, index), List.get(resolved, index))?
  end
  Ok(ids)
end

fn run_index(conn :: borrow PgConn,
  job :: IndexAttempt,
  executable :: String,
  load_inputs :: Fun(CommitKey, IndexWork) -> CommitInputs!String,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String,
  reconstruct :: Fun(CommitKey, List<ExtractedFile>) -> List<ResolvedFile>!String,
  verify_head :: Fun() -> ()!String) -> ()!String do
  let key = job.commit
  let _ = project_scope(conn, key)?
  let rows = Pg.query(conn,
    "SELECT 1 FROM public.repo_snapshots" <> snapshot_where(),
    snapshot_params(key))?
  if List.length(rows) == 1 do
    let _ = verify_head()?
    return case job.repo_sync do
      None -> Ok(())
      Some(_) -> Pg.transaction(conn, fn(tx :: borrow PgConn) do lock_index_authority(tx, job.repo_sync) end)
    end
  end
  let inputs = load_inputs(key, job.work)?
  if List.length(inputs.files) > 200
    || List.length(inputs.files) + List.length(inputs.reused_file_indexes) > 50000 do
    return Err("index input exceeds its file limit")
  end
  let _ = validate_files(inputs.files, Set.new(), 0)?
  let files = extract_files(conn, job, inputs.files, executable, read_checkout, [])?
  case job.work do
    Extract(_) -> Ok(())
    _ ->
      let resolved = reconstruct(key, files)?
      let _ = verify_head()?
      Pg.transaction(conn,
        fn(tx :: borrow PgConn) do
          let _ = lock_index_authority(tx, job.repo_sync)?
          let ids = write_indexes(tx, key, files, resolved)?
          let _ = case job.work do
            Publish -> record_manifest(tx, key, inputs.reused_file_indexes ++ ids)
            _ -> Ok(())
          end?
          recheck_index_lease(tx, job.repo_sync)
        end)
  end
end

fn prepare_repo_sync_extract(tx :: borrow PgConn,
  context :: String) -> (RepoSyncInventoryScope, RepoSyncExtractChunk, List<CheckoutFile>)!String do
  set_repo_sync_scope_in(tx, "", 0)?
  let rows = Pg.query_as(tx, "SELECT * FROM public.repo_sync_lock_extract_chunk($1::jsonb)",
    [context], ExtractScopeRow.from_row)?
  let row = case rows do
    [item] -> item?
    _ -> return Err("expected one repo.sync extract scope")
  end
  let key = RepoSyncRunKey { revision: row.revision, project_id: row.project_id, org_id: row.org_id }
  let scope = RepoSyncInventoryScope {
    key: key,
    installation_id: row.installation_id,
    repository_id: row.repository_id,
    git_ref: row.git_ref,
    basis: RepoSyncBasis { deletion_epoch: row.deletion_epoch, generation: row.generation },
    head_sha: row.head_sha,
    extractor_version: row.extractor_version
  }
  let chunk = RepoSyncExtractChunk {
    revision: row.revision, inventory_digest: row.inventory_digest, chunk_no: row.chunk_no
  }
  let entries = read_repo_sync_inventory_chunk_in(tx, key, chunk.inventory_digest, chunk.chunk_no)?
  if List.length(entries) == 0 || List.length(entries) > 200 do
    return Err("invalid sealed source chunk file count")
  end
  let files = for entry in entries do
    case (entry.blob_sha, entry.byte_size) do
      (Some(sha), Some(size)) when entry.chunk_no == Some(chunk.chunk_no)
        && entry.kind == Some("source") && entry.reason == None && entry.ordinal > 0
        && size <= 524288 && language(entry.path) != "" ->
        CheckoutFile { path: entry.path, blob_sha: sha, size: size }
      _ -> return Err("invalid sealed source chunk entry")
    end
  end
  validate_files(files, Set.new(), 0)?
  lock_repo_sync_lease_in(tx, context)?
  Ok((scope, chunk, files))
end

fn run_repo_sync_extract(conn :: borrow PgConn,
  context :: String,
  executables :: Map<Int, String>,
  extraction_deadline :: Int,
  read_checkout :: Fun(RepoSyncInventoryScope, CheckoutFile) -> Bytes!String) -> RepoSyncExtractReceipt!String do
  Pg.begin(conn)?
  let (scope, chunk, files) = prepare_repo_sync_extract(conn, context)?
  Pg.commit(conn)?
  let commit = CommitKey {
    project_id: scope.key.project_id,
    repo_id: scope.repository_id,
    commit_sha: scope.head_sha,
    extractor_version: scope.extractor_version
  }
  check_commit(commit)?
  let body = Json.parse(context)?
  let job = IndexAttempt {
    commit: commit,
    work: Extract("#{chunk.chunk_no}"),
    run_id: Json.as_string(Json.object_get(body, "effect_key")?)?,
    attempt: Json.as_int(Json.object_get(body, "attempt")?)?,
    extraction_deadline: extraction_deadline,
    repo_sync: Some(ChunkClaim(scope.key, context))
  }
  project_scope(conn, commit)?
  let _ = extract_files(conn, job, files, Map.get(executables, commit.extractor_version),
    fn(_key :: CommitKey, file :: CheckoutFile) do read_checkout(scope, file) end, [])?
  Pg.begin(conn)?
  set_repo_sync_scope_in(conn, scope.key.org_id, scope.key.project_id)?
  let rows = Pg.query_as(conn, "SELECT * FROM public.repo_sync_finish_extract_chunk($1::jsonb)",
    [context], RepoSyncExtractReceipt.from_row)?
  let receipt = case rows do
    [row] -> row?
    _ -> return Err("expected one repo.sync extract receipt")
  end
  Pg.commit(conn)?
  Ok(receipt)
end

## Run one sealed chunk with the original claim from the bind-github Jobs runner.
## The reader may lazily open the admitted checkout on a cache miss. Its bytes
## are verified before parsing. Cache hits and completed replays need no checkout.
pub fn extract_repo_sync_chunk(context :: String,
  database_url :: String,
  executables :: Map<Int, String>,
  read_checkout :: Fun(RepoSyncInventoryScope, CheckoutFile) -> Bytes!String) -> RepoSyncExtractReceipt!String do
  let deadline = Monotonic.now_nanos() + 50000000000
  let conn = Pg.connect(database_url)?
  let result = run_repo_sync_extract(conn, context, executables, deadline, read_checkout)
  Pg.close(conn)
  result
end

## Read the committed receipt for the exact seal and chunk inside a short transaction.
pub fn read_repo_sync_extract_receipt_in(tx :: borrow PgConn, key :: RepoSyncRunKey,
  inventory_digest :: String, chunk_no :: Int) -> Option<RepoSyncExtractReceipt>!String do
  set_repo_sync_scope_in(tx, key.org_id, key.project_id)?
  let rows = Pg.query_as(tx, "SELECT * FROM public.repo_sync_read_extract_receipt($1::bigint, $2, $3::integer)",
    ["#{key.revision}", inventory_digest, "#{chunk_no}"], RepoSyncExtractReceipt.from_row)?
  case rows do
    [] -> Ok(None)
    [row] -> Ok(Some(row?))
    _ -> Err("expected one repo.sync extract receipt")
  end
end

## The head reader must fetch the current head of the selected target ref.
## The adapter calls it after reconstruction and before acquiring publication locks.
pub fn index_repo_sync(context :: String,
  database_url :: String,
  request :: RepoSyncIndexRequest,
  executable :: String,
  load_inputs :: Fun(CommitKey, IndexWork) -> CommitInputs!String,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String,
  reconstruct :: Fun(CommitKey, List<ExtractedFile>) -> List<ResolvedFile>!String,
  read_head :: Fun(RepoSyncTarget) -> String!String) -> ()!String do
  let deadline = Monotonic.now_nanos() + 50000000000
  let job = decode_repo_sync_attempt(context, request, deadline)?
  let conn = Pg.connect(database_url)?
  let authorized = Pg.transaction(conn, fn(tx :: borrow PgConn) do lock_index_authority(tx, job.repo_sync) end)
  let result = case authorized do
    Err(error) -> Err(error)
    Ok(_) ->
      run_index(conn, job, executable, load_inputs, read_checkout, reconstruct, fn() do
        let head = read_head(request.target)?
        if head != request.commit_sha do
          Err("repo.sync branch head does not match the indexed commit")
        else
          Ok(())
        end
      end)
  end
  Pg.close(conn)
  result
end

pub fn handle_index(context :: String,
  database_url :: String,
  executable :: String,
  load_inputs :: Fun(CommitKey, IndexWork) -> CommitInputs!String,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String,
  reconstruct :: Fun(CommitKey, List<ExtractedFile>) -> List<ResolvedFile>!String) -> String do
  handle_index_with_parsers(context,
    database_url,
    Map.from_list([(1, executable), (2, executable)]),
    load_inputs,
    read_checkout,
    reconstruct)
end

pub fn handle_index_with_parsers(context :: String,
  database_url :: String,
  executables :: Map<Int, String>,
  load_inputs :: Fun(CommitKey, IndexWork) -> CommitInputs!String,
  read_checkout :: Fun(CommitKey, CheckoutFile) -> Bytes!String,
  reconstruct :: Fun(CommitKey, List<ExtractedFile>) -> List<ResolvedFile>!String) -> String do
  let deadline = Monotonic.now_nanos() + 50000000000
  case decode_attempt(context, deadline) do
    Err(_) -> Json.encode(json { action: "discard", reason: "invalid indexing job context" })
    Ok(job) ->
      case Pg.connect(database_url) do
        Err(_) -> Json.encode(json { action: "fail", reason: "index database unavailable" })
        Ok(conn) ->
          let executable = Map.get(executables, job.commit.extractor_version)
          let result = run_index(conn, job, executable, load_inputs, read_checkout, reconstruct, fn() do Ok(()) end)
          Pg.close(conn)
          case result do
            Ok(_) -> Json.encode(json { action: "complete" })
            Err(reason) ->
              let detail = case reason do
                "PARSER_CRASH" | "PARSER_TIMEOUT" | "FILE_FACTS_SCHEMA_MISMATCH" -> reason
                _ -> "index attempt failed"
              end
              Json.encode(json { action: "fail", reason: detail })
          end
      end
  end
end
