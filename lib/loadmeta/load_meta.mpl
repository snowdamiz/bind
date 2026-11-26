pub struct StreamKey do
  shard_id :: Int
  gateway_id :: String
  boot_id :: String
end

pub struct OpenStream do
  shard_id :: Int
  gateway_id :: String
  boot_id :: String
  initial_flush_ns :: Int
  claimed_through :: Int
  loaded_through :: Int
  flush_floor_ns :: Int
  closed_segment_no :: Option<Int>
end deriving(Row)

pub struct SegmentClaim do
  shard_id :: Int
  gateway_id :: String
  boot_id :: String
  segment_no :: Int
  ordinal :: Int
end deriving(Row)

pub struct LoaderLease do
  shard_id :: Int
  holder :: String
  epoch :: Int
end

pub type RetirementProof do
  CleanClose(Int)
  TerminalListing(Int, String)
end

fn read_scalar(conn :: borrow PgConn, sql :: String, params :: List<String>) -> Int!String do
  let rows = Pg.query(conn, sql, params)?
  case rows do
    row :: [] ->
      case String.to_int(Map.get(row, "value")) do
        Some(value) -> Ok(value)
        None -> Err("expected an integer from loader metadata")
      end
    _ -> Err("expected one row from loader metadata")
  end
end

# Register before the first PUT. Every trailer uses this Unix nanosecond bound or a later value.
pub fn register_stream(conn :: borrow PgConn, key :: StreamKey) -> Int!String do
  read_scalar(conn,
    "SELECT public.loader_register_stream($1::integer, $2::text, $3::text) AS value",
    ["#{key.shard_id}", key.gateway_id, key.boot_id])
end

# Use a distinct holder per loader process incarnation. None means another holder has a live lease.
pub fn acquire_lease(conn :: borrow PgConn,
  shard_id :: Int,
  holder :: String,
  ttl_ms :: Int) -> Option<LoaderLease>!String do
  let sql = "SELECT value FROM public.loader_acquire_lease($1::integer, $2::text, $3::integer) AS lease(value) "
    <> "WHERE value IS NOT NULL"
  let rows = Pg.query(conn, sql, ["#{shard_id}", holder, "#{ttl_ms}"])?
  case rows do
    [] -> Ok(None)
    row :: [] ->
      case String.to_int(Map.get(row, "value")) do
        Some(epoch) -> Ok(Some(LoaderLease { shard_id: shard_id, holder: holder, epoch: epoch }))
        None -> Err("expected an epoch from loader lease acquisition")
      end
    _ -> Err("expected at most one row from loader lease acquisition")
  end
end

pub fn renew_lease(conn :: borrow PgConn, lease :: LoaderLease, ttl_ms :: Int) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT public.loader_renew_lease($1::integer, $2::bigint, $3::text, $4::integer)",
    ["#{lease.shard_id}", "#{lease.epoch}", lease.holder, "#{ttl_ms}"])?
  Ok(())
end

pub fn open_streams(conn :: borrow PgConn, shard_id :: Int) -> List<OpenStream>!String do
  let sql = "SELECT shard_id, gateway_id, boot_id, initial_flush_ns, claimed_through, loaded_through, "
    <> "flush_floor_ns, closed_segment_no FROM public.loader_streams "
    <> "WHERE shard_id = $1::integer AND retirement_kind IS NULL ORDER BY gateway_id, boot_id"
  let rows = Pg.query(conn, sql, ["#{shard_id}"])?
  let streams = for row in rows do
    OpenStream.from_row(row)?
  end
  Ok(streams)
end

pub fn observe_segments(conn :: borrow PgConn,
  lease :: LoaderLease,
  key :: StreamKey,
  positions :: List<Int>) -> Unit!String do
  if key.shard_id != lease.shard_id do
    return Err("loader lease and stream are on different shards")
  end
  if List.length(positions) == 0 do
    return Ok(())
  end
  let numbers = String.join(List.map(positions, fn(position) -> "#{position}" end), ",")
  let _ = Pg.query(conn,
    "SELECT public.loader_observe_segments($1::integer, $2::bigint, $3::text, $4::text, $5::bigint[])",
    ["#{key.shard_id}", "#{lease.epoch}", key.gateway_id, key.boot_id, "{#{numbers}}"])?
  Ok(())
end

pub fn claim_segment(conn :: borrow PgConn,
  lease :: LoaderLease,
  key :: StreamKey,
  segment_no :: Int) -> SegmentClaim!String do
  if key.shard_id != lease.shard_id do
    return Err("loader lease and stream are on different shards")
  end
  let ordinal = read_scalar(conn,
    "SELECT public.loader_claim_segment($1::integer, $2::bigint, $3::text, $4::text, $5::bigint) AS value",
    ["#{lease.shard_id}", "#{lease.epoch}", key.gateway_id, key.boot_id, "#{segment_no}"])?
  Ok(SegmentClaim {
    shard_id: key.shard_id,
    gateway_id: key.gateway_id,
    boot_id: key.boot_id,
    segment_no: segment_no,
    ordinal: ordinal
  })
end

pub fn pending_segments(conn :: borrow PgConn,
  shard_id :: Int,
  max_segments :: Int) -> List<SegmentClaim>!String do
  let sql = "SELECT shard_id, gateway_id, boot_id, segment_no, ordinal FROM public.loader_segments "
    <> "WHERE shard_id = $1::integer AND flush_ns IS NULL ORDER BY ordinal LIMIT $2::integer"
  let rows = Pg.query(conn, sql, ["#{shard_id}", "#{max_segments}"])?
  let segments = for row in rows do
    SegmentClaim.from_row(row)?
  end
  Ok(segments)
end

# Call on the finish transaction's connection once the load has completed.
pub fn mark_segment_loaded(conn :: borrow PgConn,
  lease :: LoaderLease,
  ordinal :: Int,
  flush_ns :: Int,
  closed :: Bool) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT public.loader_mark_segment_loaded($1::integer, $2::bigint, $3::bigint, $4::bigint, $5::boolean)",
    ["#{lease.shard_id}", "#{lease.epoch}", "#{ordinal}", "#{flush_ns}", "#{closed}"])?
  Ok(())
end

# TerminalListing carries the final position and a reference to external fence, settlement, and listing evidence.
pub fn retire_stream(conn :: borrow PgConn,
  lease :: LoaderLease,
  key :: StreamKey,
  proof :: RetirementProof) -> Unit!String do
  if key.shard_id != lease.shard_id do
    return Err("loader lease and stream are on different shards")
  end
  let sql = "SELECT public.loader_retire_stream($1::integer, $2::bigint, $3::text, $4::text, $5::bigint, "
  let params = ["#{lease.shard_id}", "#{lease.epoch}", key.gateway_id, key.boot_id]
  let _ = case proof do
    CleanClose(last_segment_no) ->
      Pg.query(conn, sql <> "'clean', NULL)", List.append(params, "#{last_segment_no}"))?
    TerminalListing(last_segment_no, evidence_ref) ->
      Pg.query(conn,
        sql <> "'terminal', $6::text)",
        List.append(List.append(params, "#{last_segment_no}"), evidence_ref))?
  end
  Ok(())
end

pub fn shard_watermark(conn :: borrow PgConn, shard_id :: Int) -> Int!String do
  read_scalar(conn,
    "SELECT coalesce((SELECT watermark_ns FROM public.loader_shards "
      <> "WHERE shard_id = $1::integer), 0) AS value",
    ["#{shard_id}"])
end
