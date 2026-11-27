from DeletionJournal import DeletionDecision, read_project_deletions
from EventVisibility import (
  DirtyEventBucket,
  EventVisibilitySnapshot,
  compile_event_predicate,
  read_event_visibility
)
from LoadMeta import shard_watermark

pub struct RollupProject do
  org_id :: String
  project_id :: Int
  endpoint :: String
  user :: String
  password :: String
  insert_quorum :: Int
end

pub type RollupOutcome do
  Refreshed
  StaleRevision
  StaleDeletion
  WaitingForWatermark
  WriteReserved
end

pub struct BucketRefresh do
  bucket :: DirtyEventBucket
  outcome :: RollupOutcome!String
end

pub fn read_settled_watermark(pool :: PoolHandle, shard_id :: Int) -> Int!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) -> shard_watermark(conn, shard_id) end)
end

fn bucket_settled(minute_ms :: Int, watermark_ns :: Int) -> Bool!String do
  if minute_ms < 0 || minute_ms > 4294967280000 || minute_ms % 60000 != 0 do
    return Err("event rollup requires a UTC minute in the ClickHouse DateTime range")
  end
  if watermark_ns < 0 do
    return Err("event rollup requires a nonnegative shard watermark")
  end
  # The watermark is exclusive. The whole half-open bucket must be three minutes behind it.
  Ok((minute_ms + 240000) * 1000000 <= watermark_ns)
end

fn validate_target(target :: RollupProject) -> Unit!String do
  if target.project_id < 1 || target.project_id > 4294967295 || target.insert_quorum < 1 do
    return Err("event rollup requires a positive UInt32 project and a positive insert quorum")
  end
  let tls = String.starts_with(target.endpoint, "https://")
  let loopback = String.starts_with(target.endpoint, "http://127.0.0.1:")
  if (!tls && !loopback)
    || String.contains(target.endpoint, "?")
    || String.contains(target.endpoint, "#")
    || String.contains(target.endpoint, "@") do
    return Err("event rollup requires direct ClickHouse HTTPS or local loopback without userinfo, query or fragment")
  end
  let proxy_vars = [
    "ALL_PROXY",
    "all_proxy",
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy"
  ]
  if List.any(proxy_vars, fn name -> Env.get(name, "") != "" end) do
    return Err("event rollup requires a direct connection without an HTTP proxy")
  end
  Ok(())
end

fn set_project_scope(conn :: borrow PgConn, target :: RollupProject) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [target.org_id, "#{target.project_id}"])?
  Ok(())
end

fn time_bounds(minute_ms :: Int) -> String do
  "ts >= fromUnixTimestamp64Milli(#{minute_ms}, 'UTC') "
    <> "AND ts < fromUnixTimestamp64Milli(#{minute_ms + 60000}, 'UTC')"
end

fn clickhouse_post(target :: RollupProject,
  sql :: String,
  query_id :: String,
  env_hex :: String,
  max_response :: Int) -> String!String do
  let project = "#{target.project_id}"
  let request = Http.build(:post, target.endpoint)
    |> Http.header("X-ClickHouse-User", target.user)
    |> Http.header("X-ClickHouse-Key", target.password)
    |> Http.header("Connection", "close")
    |> Http.query("SQL_bind_project", project)
    |> Http.query("quota_key", project)
    |> Http.query("wait_end_of_query", "1")
    |> Http.timeout(12000)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(max_response)
  let request = if query_id == "" do
    request
      |> Http.query("readonly", "1")
  else
    request
      |> Http.query("query_id", query_id)
      |> Http.query("param_rollup_env", env_hex)
      |> Http.query("insert_deduplication_token", query_id)
  end
  case Http.send(Http.body(request, sql)) do
    Ok(response) ->
      if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
        return Err("ClickHouse rollup request failed (HTTP #{response.status})")
      end
      let body_size = Bytes.length(response.body_bytes)
      if query_id != ""
        && (body_size != 0 || Map.get(response.headers, "x-clickhouse-query-id") != query_id) do
        return Err("ClickHouse rollup write confirmation was invalid")
      end
      if response.body == "" && body_size != 0 do
        return Err("ClickHouse rollup discovery response was invalid UTF-8")
      end
      Ok(response.body)
    Err(_) -> Err("ClickHouse rollup transport failed")
  end
end

fn lock_epoch(conn :: borrow PgConn, target :: RollupProject, epoch :: Int) -> Bool!String do
  let rows = Pg.query(conn,
    "SELECT public.event_lock_rollup_deletion_epoch($1::bigint, $2::bigint) AS locked",
    ["#{target.project_id}", "#{epoch}"])?
  case rows do
    [row] ->
      case Map.get(row, "locked") do
        "t" -> Ok(true)
        "f" -> Ok(false)
        _ -> Err("invalid event rollup epoch lock response")
      end
    _ -> Err("missing event rollup epoch lock response")
  end
end

## Stage visible keys and existing rollup keys in one closed minute.
## Existing rollups must be staged even if deletion emptied the base bucket.
pub fn stage_event_rollup_minute(pool :: PoolHandle,
  target :: RollupProject,
  watermark_ns :: Int,
  minute_ms :: Int) -> Int!String do
  validate_target(target)?
  if !bucket_settled(minute_ms, watermark_ns)? do
    return Err("initial event rollup minute is waiting for the watermark")
  end
  let snapshot = read_event_visibility(pool, target.org_id, target.project_id)?
  let deletion = read_project_deletions(pool, target.org_id, target.project_id)?
  let predicate = compile_event_predicate(snapshot, deletion.journal)?
  let minute = "toDateTime(#{minute_ms / 1000}, 'UTC')"
  let sql = """
SELECT toString(event_id) AS event_id, hex(substring(env, 1, 1025)) AS env_hex
FROM (
  SELECT event_id, env FROM bind.events WHERE #{predicate.sql} AND #{time_bounds(minute_ms)}
  UNION ALL
  SELECT event_id, env FROM bind.event_counts_1m WHERE project_id = #{target.project_id} AND minute = #{minute}
)
GROUP BY event_id, env
LIMIT 1025
FORMAT JSON
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("event rollup discovery exceeds the ClickHouse SQL body budget")
  end
  let buckets = clickhouse_post(target, sql, "", "", 2300000)?
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
      set_project_scope(conn, target)?
      if !lock_epoch(conn, target, deletion.epoch)? do
        return Err("deletion journal changed during rollup discovery")
      end
      let rows = Pg.query(conn,
        "SELECT public.event_stage_rollup_minute($1::bigint, to_timestamp(($2::bigint / 1000)::double precision), "
          <> "($3::jsonb)->'data') AS staged",
        ["#{target.project_id}", "#{minute_ms}", buckets])?
      Option.ok_or(String.to_int(Map.get(List.head(rows), "staged")), "invalid staged bucket count")
    end)
end

fn refresh_key(target :: RollupProject, bucket :: DirtyEventBucket) -> List<String> do
  ["#{target.project_id}", U64.to_string(bucket.event_id), bucket.env, "#{bucket.minute_ms}"]
end

fn reserve_write(pool :: PoolHandle,
  target :: RollupProject,
  key :: List<String>) -> String!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL synchronous_commit = on", [])?
      set_project_scope(conn, target)?
      let rows = Pg.query(conn,
        "SELECT coalesce(public.event_reserve_rollup_write($1::bigint, $2::bigint, $3, "
          <> "to_timestamp(($4::bigint / 1000)::double precision), $5)::text, '') AS attempt",
        List.append(key, target.endpoint))?
      Ok(Map.get(List.head(rows), "attempt"))
    end)
end

fn release_write(conn :: borrow PgConn, key :: List<String>, attempt :: String) -> Unit!String do
  let rows = Pg.query(conn,
    "SELECT public.event_release_rollup_write($1::bigint, $2::bigint, $3, "
      <> "to_timestamp(($4::bigint / 1000)::double precision), $5::uuid) AS released",
    List.append(key, attempt))?
  if Map.get(List.head(rows), "released") != "t" do
    return Err("event rollup write reservation disappeared")
  end
  Ok(())
end

fn claim_refresh(conn :: borrow PgConn, key :: List<String>, revision :: Int) -> Bool!String do
  let rows = Pg.query(conn,
    "SELECT public.event_claim_rollup_refresh($1::bigint, $2::bigint, $3, "
      <> "to_timestamp(($4::bigint / 1000)::double precision), $5::bigint) AS claimed",
    List.append(key, "#{revision}"))?
  case Map.get(List.head(rows), "claimed") do
    "t" -> Ok(true)
    "f" -> Ok(false)
    _ -> Err("invalid event rollup claim response")
  end
end

fn refresh_bucket(pool :: PoolHandle,
  target :: RollupProject,
  watermark_ns :: Int,
  snapshot :: EventVisibilitySnapshot,
  deletion :: DeletionDecision,
  bucket :: DirtyEventBucket) -> RollupOutcome!String do
  validate_target(target)?
  if target.project_id != snapshot.project_id
    || !List.any(snapshot.dirty,
      fn(candidate) -> candidate.event_id == bucket.event_id
        && candidate.env == bucket.env
        && candidate.minute_ms == bucket.minute_ms
        && candidate.revision == bucket.revision end) do
    return Err("event rollup bucket and revision must come from the visibility snapshot")
  end
  if !bucket_settled(bucket.minute_ms, watermark_ns)? do
    return Ok(WaitingForWatermark)
  end
  let env = Bytes.from_utf8(bucket.env)
  if Bytes.length(env) > 1024 do
    return Err("event rollup environment exceeds 1024 bytes")
  end
  let predicate = compile_event_predicate(snapshot, deletion.journal)?
  let id = U64.to_string(bucket.event_id)
  let env_filter = "event_id = #{id} AND env = unhex({rollup_env:String})"
  let minute = "toDateTime(#{bucket.minute_ms / 1000}, 'UTC')"
  let delete_sql = """
ALTER TABLE bind.event_counts_1m DELETE
WHERE project_id = #{target.project_id} AND #{env_filter} AND minute = #{minute}
SETTINGS mutations_sync = 2
"""
  let insert_sql = """
INSERT INTO bind.event_counts_1m (project_id, event_id, env, minute, event_count, actors_hll)
SETTINGS async_insert = 0, insert_quorum = #{target.insert_quorum},
  insert_deduplicate = 1
SELECT toUInt32(#{target.project_id}), toUInt64(#{id}), unhex({rollup_env:String}), #{minute},
  count(), uniqHLL12State(actor)
FROM bind.events
WHERE #{predicate.sql} AND #{env_filter} AND #{time_bounds(bucket.minute_ms)}
HAVING count() > 0
"""
  if Bytes.length(Bytes.from_utf8(insert_sql)) > 196608 do
    return Err("event rollup exceeds the ClickHouse SQL body budget")
  end
  let key = refresh_key(target, bucket)
  let attempt = reserve_write(pool, target, key)?
  if attempt == "" do
    return Ok(WriteReserved)
  end
  let env_hex = Bytes.to_hex(env)
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
      set_project_scope(conn, target)?
      if !lock_epoch(conn, target, deletion.epoch)? do
        release_write(conn, key, attempt)?
        return Ok(StaleDeletion)
      end
      if !claim_refresh(conn, key, bucket.revision)? do
        release_write(conn, key, attempt)?
        return Ok(StaleRevision)
      end
      let query = "bind-event-rollup-#{attempt}"
      let _ = clickhouse_post(target, delete_sql, query <> "-delete", env_hex, 4096)?
      let _ = clickhouse_post(target, insert_sql, query <> "-insert", env_hex, 4096)?
      let _ = Pg.query(conn,
        "SELECT public.event_finish_rollup_epoch_refresh($1::bigint, $2::bigint, $3, "
          <> "to_timestamp(($4::bigint / 1000)::double precision), $5::uuid, $6::bigint)",
        key ++ [attempt, "#{deletion.epoch}"])?
      Ok(Refreshed)
    end)
end

## Recompute one exact revision using the authorized live journal.
pub fn refresh_event_rollup_bucket(pool :: PoolHandle,
  target :: RollupProject,
  watermark_ns :: Int,
  snapshot :: EventVisibilitySnapshot,
  bucket :: DirtyEventBucket) -> RollupOutcome!String do
  let deletion = read_project_deletions(pool, target.org_id, target.project_id)?
  refresh_bucket(pool, target, watermark_ns, snapshot, deletion, bucket)
end

## Read one project snapshot and attempt its dirty buckets independently.
pub fn refresh_dirty_event_rollups(pool :: PoolHandle,
  target :: RollupProject,
  watermark_ns :: Int) -> List<BucketRefresh>!String do
  let snapshot = read_event_visibility(pool, target.org_id, target.project_id)?
  let deletion = read_project_deletions(pool, target.org_id, target.project_id)?
  let outcomes = for bucket in snapshot.dirty do
    BucketRefresh {
      bucket: bucket,
      outcome: refresh_bucket(pool, target, watermark_ns, snapshot, deletion, bucket)
    }
  end
  Ok(outcomes)
end
