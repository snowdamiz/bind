from ChatToolScope import ChatToolScope
from ResultAuthority import (
  ResultThread, ResultTurn, ResultBasis, exact_uuid, thread_params, result_thread, lock_member,
  current_basis, load_turn, matching_basis, lock_turn, durable_result_write, result_error
)
from ResultWire import (
  QueryResultInput, PreviewDraftInput, StoredModelResult, ResultPayload, parse_result_number,
  bytes_in, prepare_query_payload, prepare_preview_payload
)

pub type ResultKind do
  QueryResult
  PreviewResult
end

pub struct ResultCall do
  turn :: ResultTurn
  call_index :: Int
  call_digest :: String
  result_id :: String
  preview_id :: Option<String>
  published :: Bool
end

pub struct StoredQueryEvidence do
  result_id :: String
  scope :: ChatToolScope
  query_json :: String
  from_ns :: Int
  until_ns :: Int
end

pub struct StoredWebResult do
  result_id :: String
  kind :: ResultKind
  web_json :: String
end

pub struct StoredWebPreview do
  item_spec :: String
  web_json :: String
end

pub struct StoredResultSource do
  query_backed :: Bool
  query_from_ns :: Int
  # Zero means publication retained only the storage cap as a deadline.
  source_limited_expires_ns :: Int
end

pub struct StoredPreview do
  id :: String
  scope :: ChatToolScope
  basis :: ResultBasis
  item_spec :: String
end

## The authenticated caller supplies the stored ask request ID. The database
## assigns the cutoff and captures the query authorities once for that ask.
pub fn open_result_turn(pool :: PoolHandle, thread :: ResultThread, request_id :: String) -> ResultTurn!String do
  if !exact_uuid(request_id) do return Err("result_scope_denied") end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    lock_member(conn, thread)?
    let basis = current_basis(conn, thread.project_id)?
    durable_result_write(conn)?
    let _ = Pg.execute(conn, """
      INSERT INTO public.chat_result_turns
        (project_id, user_id, thread_id, turn_id, cutoff_ns, registry_epoch, deletion_epoch)
      SELECT project_id, user_id, thread_id, request_id,
             (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint, $5::bigint, $6::bigint
      FROM public.chat_messages
      WHERE (project_id, user_id, thread_id, request_id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid)
      ON CONFLICT (project_id, user_id, thread_id, turn_id) DO NOTHING
      """, thread_params(thread) ++ [request_id, "#{basis.registry_epoch}", "#{basis.deletion_epoch}"])?
    let turn = Option.ok_or(load_turn(conn, thread, request_id)?, "result_scope_denied")?
    if !matching_basis(turn.basis, basis) do return Err("result_authority_changed") end
    Ok(turn)
  end)
  Result.map_err(result, result_error)
end

fn call_params(turn :: ResultTurn, call_index :: Int) -> List<String> do
  thread_params(result_thread(turn.scope)) ++ [turn.scope.turn_id, "#{call_index}"]
end

fn read_call(conn :: borrow PgConn, turn :: ResultTurn, call_index :: Int) -> Option<ResultCall>!String do
  let rows = Pg.query(conn, """
    SELECT result_number, preview_id, call_digest, publication_digest IS NOT NULL AS published
    FROM public.chat_result_calls
    WHERE (project_id, user_id, thread_id, turn_id, call_index) =
          ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint)
    """, call_params(turn, call_index))?
  case rows do
    [row] ->
      let preview_id = case Map.get(row, "preview_id") do
        "" -> None
        id -> Some(id)
      end
      Ok(Some(ResultCall {
        turn: turn, call_index: call_index, call_digest: Map.get(row, "call_digest"),
        result_id: "r" <> Map.get(row, "result_number"), preview_id: preview_id,
        published: Map.get(row, "published") == "t"
      }))
    _ -> Ok(None)
  end
end

## Reserve before dispatch. Retries pass the same checked argument serialization
## and call index. Failed executions can leave a gap in the displayed IDs.
pub fn reserve_result_call(pool :: PoolHandle, turn :: ResultTurn, call_index :: Int,
  kind :: ResultKind, checked_arguments :: String) -> ResultCall!String do
  if call_index < 0 || call_index > 9 || bytes_in(checked_arguments) < 2
    || bytes_in(checked_arguments) > 65536 do return Err("result_invalid") end
  let digest = Crypto.sha256_hex(Bytes.from_utf8(checked_arguments))
  let preview = kind == PreviewResult
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    lock_turn(conn, turn)?
    let thread = thread_params(result_thread(turn.scope))
    let locked = Pg.query(conn, """
      SELECT 1 FROM public.chat_threads
      WHERE (project_id, user_id, id) = ($1::bigint, $2::uuid, $3::uuid) FOR NO KEY UPDATE
      """, thread)?
    if List.length(locked) != 1 do return Err("result_scope_denied") end
    let entry = case read_call(conn, turn, call_index)? do
      Some(existing) -> existing
      None ->
        durable_result_write(conn)?
        let _ = Pg.execute(conn, """
          WITH next AS (
            UPDATE public.chat_threads SET result_count = result_count + 1
            WHERE (project_id, user_id, id) = ($1::bigint, $2::uuid, $3::uuid)
            RETURNING result_count
          )
          INSERT INTO public.chat_result_calls
            (project_id, user_id, thread_id, turn_id, call_index, call_digest, result_number, preview_id)
          SELECT $1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint, $6::text,
                 result_count, CASE WHEN $7::boolean THEN gen_random_uuid() END
          FROM next
          """, call_params(turn, call_index) ++ [digest, Json.encode_bool(preview)])?
        Option.ok_or(read_call(conn, turn, call_index)?, "result_scope_denied")?
    end
    if entry.call_digest != digest || Option.is_some(entry.preview_id) != preview do
      return Err("result_call_conflict")
    end
    Ok(entry)
  end)
  Result.map_err(result, result_error)
end

fn publication_digest(payload :: ResultPayload) -> String do
  let fields = [payload.query_json, payload.from_ns, payload.until_ns, payload.web_json,
    payload.model_json, payload.item_json, payload.source_expires_ns]
  let digests = List.map(fields, fn field -> Crypto.sha256_hex(Bytes.from_utf8(field)) end)
  Crypto.sha256_hex(Bytes.from_utf8(String.join(digests, "")))
end

fn publish_payload(conn :: borrow PgConn, entry :: ResultCall, payload :: ResultPayload) -> Unit!String do
  let number = Option.ok_or(parse_result_number(entry.result_id), "result_invalid")?
  let preview_id = Option.unwrap_or(entry.preview_id, "")
  if entry.call_index < 0 || entry.call_index > 9 || (Option.is_some(entry.preview_id) && !exact_uuid(preview_id)) do
    return Err("result_invalid")
  end
  let scope = call_params(entry.turn, entry.call_index)
  let identity = scope ++ [number, entry.call_digest, preview_id]
  let rows = Pg.query(conn, """
    SELECT publication_digest FROM public.chat_result_calls
    WHERE (project_id, user_id, thread_id, turn_id, call_index, result_number, call_digest) =
          ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint, $6::integer, $7::text)
      AND preview_id IS NOT DISTINCT FROM nullif($8, '')::uuid
    FOR NO KEY UPDATE
    """, identity)?
  case rows do
    [row] ->
      let digest = publication_digest(payload)
      case Map.get(row, "publication_digest") do
        "" ->
          durable_result_write(conn)?
          let saved = Pg.execute(conn, """
            WITH clock AS (SELECT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint AS now_ns),
            lifetime AS (SELECT now_ns, least(now_ns + 86400000000000, nullif($5, '')::bigint) AS expires_ns
                         FROM clock)
            INSERT INTO public.chat_result_payloads
              (project_id, user_id, thread_id, result_number, published_ns, expires_ns, web_json, model_json, item_json)
            SELECT $1::bigint, $2::uuid, $3::uuid, $4::integer, now_ns, expires_ns,
                   $6::json, nullif($7, '')::json, nullif($8, '')::json
            FROM lifetime WHERE expires_ns > now_ns
            """, thread_params(result_thread(entry.turn.scope)) ++
              [number, payload.source_expires_ns, payload.web_json, payload.model_json, payload.item_json])?
          if saved != 1 do return Err("result_expired") end
          let updated = Pg.execute(conn, """
            UPDATE public.chat_result_calls
            SET publication_digest = $6, query_json = nullif($7, '')::json,
                from_ns = nullif($8, '')::bigint, until_ns = nullif($9, '')::bigint
            WHERE (project_id, user_id, thread_id, turn_id, call_index) =
                  ($1::bigint, $2::uuid, $3::uuid, $4::uuid, $5::smallint)
            """, scope ++ [digest, payload.query_json, payload.from_ns, payload.until_ns])?
          if updated != 1 do return Err("result_store_unavailable") end
          Ok(())
        previous when previous == digest -> Ok(())
        _ -> Err("result_publication_conflict")
      end
    _ -> Err("result_call_conflict")
  end
end

pub fn publish_query_result(pool :: PoolHandle, entry :: ResultCall, query :: QueryResultInput) -> Unit!String do
  if Option.is_some(entry.preview_id) || entry.result_id != query.result_id
    || entry.turn.basis.deletion_epoch != query.deletion_epoch do return Err("result_invalid") end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let payload = prepare_query_payload(conn, query, entry.turn.scope.cutoff_ns)?
    lock_turn(conn, entry.turn)?
    publish_payload(conn, entry, payload)
  end)
  Result.map_err(result, result_error)
end

pub fn publish_preview_draft(pool :: PoolHandle, entry :: ResultCall, draft :: PreviewDraftInput) -> Unit!String do
  let source = draft.scope
  let expected = entry.turn.scope
  if !Option.is_some(entry.preview_id) || source.project_id != expected.project_id
    || source.org_id != expected.org_id || source.user_id != expected.user_id
    || source.thread_id != expected.thread_id || source.turn_id != expected.turn_id
    || source.cutoff_ns != expected.cutoff_ns || !matching_basis(draft.basis, entry.turn.basis) do
    return Err("result_invalid")
  end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let payload = prepare_preview_payload(conn, draft)?
    lock_turn(conn, entry.turn)?
    publish_payload(conn, entry, payload)
  end)
  Result.map_err(result, result_error)
end

# The selection is repository SQL. IDs and scope always use bound parameters.
fn lookup(conn :: borrow PgConn, thread :: ResultThread, basis :: ResultBasis,
  number :: String, preview_id :: String, projection :: String) -> List<Map<String, String>>!String do
  Pg.query(conn, "SELECT " <> projection <> " " <> """
    FROM public.chat_result_calls AS entry
    JOIN public.chat_result_turns AS turn USING (project_id, user_id, thread_id, turn_id)
    LEFT JOIN public.chat_result_payloads AS payload USING (project_id, user_id, thread_id, result_number)
    WHERE (entry.project_id, entry.user_id, entry.thread_id) = ($1::bigint, $2::uuid, $3::uuid)
      AND (entry.result_number = nullif($4, '')::integer OR entry.preview_id = nullif($5, '')::uuid)
      AND turn.registry_epoch = $6::bigint AND turn.deletion_epoch = $7::bigint
      AND entry.publication_digest IS NOT NULL
    """, thread_params(thread) ++ [number, preview_id, "#{basis.registry_epoch}", "#{basis.deletion_epoch}"])
end

fn read_thread_result(pool :: PoolHandle, thread :: ResultThread, result_id :: String,
  projection :: String) -> Option<Map<String, String>>!String do
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    lock_member(conn, thread)?
    let basis = current_basis(conn, thread.project_id)?
    case parse_result_number(result_id) do
      None -> Ok(None)
      Some(number) ->
        let rows = lookup(conn, thread, basis, number, "", projection)?
        case rows do
          [row] -> Ok(Some(row))
          _ -> Ok(None)
        end
    end
  end)
  Result.map_err(result, result_error)
end

pub fn read_web_result(pool :: PoolHandle, thread :: ResultThread, result_id :: String) -> Option<StoredWebResult>!String do
  let found = read_thread_result(pool, thread, result_id, "payload.web_json::text AS body, entry.preview_id")?
  case found do
    Some(row) when Map.get(row, "body") != "" ->
      let kind = if Map.get(row, "preview_id") == "" do QueryResult else PreviewResult end
      Ok(Some(StoredWebResult { result_id: result_id, kind: kind, web_json: Map.get(row, "body") }))
    _ -> Ok(None)
  end
end

## The preview UUID and result number must identify the same call. Read the
## item and its display rows in one current-epoch, expiry-checked snapshot.
pub fn read_web_preview(pool :: PoolHandle,
  thread :: ResultThread,
  result_id :: String,
  preview_id :: String) -> Option<StoredWebPreview>!String do
  if !exact_uuid(preview_id) do
    return Ok(None)
  end
  let found = read_thread_result(pool,
    thread,
    result_id,
    "entry.preview_id, payload.item_json::text AS item, payload.web_json::text AS body")?
  case found do
    Some(row) when Map.get(row, "preview_id") == preview_id
      && Map.get(row, "item") != ""
      && Map.get(row, "body") != "" ->
      Ok(Some(StoredWebPreview { item_spec: Map.get(row, "item"), web_json: Map.get(row, "body") }))
    _ -> Ok(None)
  end
end

## Read source facts from a live result owned by this turn. The storage cap
## alone leaves the source deadline unknown. For a query, retain the executed
## lower bound so the dispatcher can check source retention again.
pub fn read_result_source(pool :: PoolHandle, entry :: ResultCall) -> Option<StoredResultSource>!String do
  let scope = entry.turn.scope
  let found = read_thread_result(pool, result_thread(scope), entry.result_id, """
    entry.turn_id, payload.expires_ns IS NOT NULL AS live,
    CASE WHEN entry.preview_id IS NULL THEN true
      ELSE json_array_length(payload.web_json->'results') > 0 END AS query_backed,
    coalesce(entry.from_ns, 0) AS query_from_ns,
    CASE WHEN payload.expires_ns - payload.published_ns < 86400000000000
      THEN payload.expires_ns ELSE 0 END AS source_limited_expires_ns
    """)?
  case found do
    Some(row) when Map.get(row, "live") == "t" && Map.get(row, "turn_id") == scope.turn_id ->
      Ok(Some(StoredResultSource { query_backed: Map.get(row, "query_backed") == "t",
        query_from_ns: read_integer(row, "query_from_ns")?,
        source_limited_expires_ns: read_integer(row, "source_limited_expires_ns")? }))
    _ -> Ok(None)
  end
end

pub fn read_model_result(pool :: PoolHandle, thread :: ResultThread, result_id :: String) -> Option<StoredModelResult>!String do
  let found = read_thread_result(pool, thread, result_id, "payload.model_json::text AS body")?
  case found do
    Some(row) when Map.get(row, "body") != "" ->
      Ok(Some(StoredModelResult { thread_id: thread.thread_id, result_id: result_id, model_json: Map.get(row, "body") }))
    _ -> Ok(None)
  end
end

## The executed query and its absolute bounds remain available after rows expire.
pub fn read_query_evidence(pool :: PoolHandle, thread :: ResultThread, result_id :: String) -> Option<StoredQueryEvidence>!String do
  let found = read_thread_result(pool, thread, result_id,
    "entry.query_json::text AS body, entry.from_ns, entry.until_ns, turn.turn_id, turn.cutoff_ns")?
  case found do
    Some(row) when Map.get(row, "body") != "" ->
      let scope = scope_from_result(thread, row)?
      let window_start = read_integer(row, "from_ns")?
      let until = read_integer(row, "until_ns")?
      Ok(Some(StoredQueryEvidence { result_id: result_id, scope: scope,
        query_json: Map.get(row, "body"), from_ns: window_start, until_ns: until }))
    _ -> Ok(None)
  end
end

fn read_integer(row :: Map<String, String>, key :: String) -> Int!String do
  Option.ok_or(String.to_int(Map.get(row, key)), "result_store_unavailable")
end

fn scope_from_result(thread :: ResultThread, row :: Map<String, String>) -> ChatToolScope!String do
  let cutoff = read_integer(row, "cutoff_ns")?
  Ok(ChatToolScope { project_id: thread.project_id, org_id: thread.org_id, user_id: thread.user_id,
    thread_id: thread.thread_id, turn_id: Map.get(row, "turn_id"), cutoff_ns: cutoff })
end

## The save adapter passes its current turn and authorized deletion epoch.
## The returned scope belongs to the original preview, possibly an earlier ask.
pub fn lookup_preview_draft(pool :: PoolHandle, turn :: ResultTurn, preview_id :: String,
  deletion_epoch :: Int) -> Option<StoredPreview>!String do
  if turn.basis.deletion_epoch != deletion_epoch do return Err("result_authority_changed") end
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    lock_turn(conn, turn)?
    if !exact_uuid(preview_id) do return Ok(None) end
    let thread = result_thread(turn.scope)
    let rows = lookup(conn, thread, turn.basis, "", preview_id,
      "payload.item_json::text AS body, turn.turn_id, turn.cutoff_ns")?
    case rows do
      [row] when Map.get(row, "body") != "" ->
        let scope = scope_from_result(thread, row)?
        if scope.cutoff_ns > turn.scope.cutoff_ns do return Ok(None) end
        Ok(Some(StoredPreview { id: preview_id, scope: scope, basis: turn.basis, item_spec: Map.get(row, "body") }))
      _ -> Ok(None)
    end
  end)
  Result.map_err(result, result_error)
end

## Run from the maintenance connection as bind_worker. Each invocation removes
## up to 1,000 expired payloads and leaves call identity and query evidence.
pub fn purge_expired_results(pool :: PoolHandle, limit :: Int) -> Int!String do
  if limit < 1 || limit > 1000 do return Err("result_invalid") end
  let result = Pool.query(pool, "SELECT public.chat_result_purge_expired($1::integer) AS removed", ["#{limit}"])
  case Result.map_err(result, result_error)? do
    [row] -> read_integer(row, "removed")
    _ -> Err("result_store_unavailable")
  end
end
