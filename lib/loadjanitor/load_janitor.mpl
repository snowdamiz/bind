from LoadMeta import LoaderLease, SegmentClaim
from JanitorSlot import SourceSlot, read_source, store_identity
from ObjectStore import ObjectStore
from Segment import IndexedRecord, decode_segment
from StreamFence import Retirement, retire_verified_settled_slot

struct Candidate do
  ordinal :: Int
  gateway_id :: String
  boot_id :: String
  segment_no :: Int
  first_ordinal :: Int
  target_incarnation :: String
  wire_sha256 :: String
  original_rows :: Int
  flush_ns :: Int
  closed :: Bool
end deriving(Row)

pub type JanitorResult do
  Retained
  Retired
end

fn candidates(conn :: borrow PgConn,
  store :: ObjectStore,
  lease :: LoaderLease,
  after_ordinal :: Int,
  limit :: Int) -> List<Candidate>!String do
  let rows = Pg.query_as(conn,
    "SELECT * FROM public.loader_retirement_candidates($1::text, $2::integer, $3::bigint, $4::text, $5::bigint, $6::integer)",
    [
      store_identity(store),
      "#{lease.shard_id}",
      "#{lease.epoch}",
      lease.holder,
      "#{after_ordinal}",
      "#{limit}"
    ],
    Candidate.from_row)?
  Ok(for row in rows do
    row?
  end)
end

pub fn eligible_ordinals(conn :: borrow PgConn,
  store :: ObjectStore,
  lease :: LoaderLease,
  after_ordinal :: Int,
  limit :: Int) -> List<Int>!String do
  let rows = candidates(conn, store, lease, after_ordinal, limit)?
  Ok(List.map(rows, fn row -> row.ordinal end))
end

fn admit(conn :: borrow PgConn,
  store :: ObjectStore,
  lease :: LoaderLease,
  row :: Candidate,
  source :: SourceSlot,
  attempt :: String) -> Bool!String do
  if !Map.has_key(source.response.headers, "etag") do
    return Err("retirement data has no ETag")
  end
  let etag = Map.get(source.response.headers, "etag")
  let rows = Pg.query(conn,
    "SELECT public.loader_admit_retirement($1::text, $2::integer, $3::bigint, $4::text, $5::bigint, $6::text, "
      <> "$7::text, $8::bigint, $9::bigint, $10::text, $11::text, $12::text, $13::text, $14::text) AS admitted",
    [
      store_identity(store),
      "#{lease.shard_id}",
      "#{lease.epoch}",
      lease.holder,
      "#{row.ordinal}",
      row.gateway_id,
      row.boot_id,
      "#{row.segment_no}",
      "#{row.first_ordinal}",
      row.target_incarnation,
      source.wire_sha256,
      source.write_id,
      etag,
      attempt
    ])?
  case rows do
    [result] -> Ok(Map.get(result, "admitted") == "t")
    _ -> Err("retirement admission did not return a result")
  end
end

fn valid_row(row :: IndexedRecord) -> Bool do
  case row.disposition do
    ValidRecord(_) -> true
    BadRecord(_, _) -> false
  end
end

fn retire_candidate(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  row :: Candidate) -> JanitorResult!String do
  let claim = SegmentClaim {
    shard_id: lease.shard_id,
    gateway_id: row.gateway_id,
    boot_id: row.boot_id,
    segment_no: row.segment_no,
    ordinal: row.ordinal
  }
  let source = read_source(store, secret, claim)?
  if source.wire_sha256 != row.wire_sha256 do
    return Err("retirement data differs from the pinned segment")
  end
  # Recheck all physical rows, including those in duplicate batches and data
  # finished before quarantine receipts existed.
  case decode_segment(source.response.body_bytes) do
    Err(_) -> return Ok(JanitorResult.Retained)
    Ok(decoded) ->
      if decoded.rows != row.original_rows
        || decoded.flush_time_ns != row.flush_ns
        || decoded.closed != row.closed
        || !List.all(decoded.batches, fn batch -> List.all(batch.records, valid_row) end) do
        return Ok(JanitorResult.Retained)
      end
  end
  if Process.shutdown_requested() do
    return Ok(JanitorResult.Retained)
  end
  let attempt = case Crypto.random_bytes(32) do
    Ok(bytes) -> Bytes.to_hex(bytes)
    Err(_) -> return Err("cannot create retirement admission identity")
  end
  if !admit(conn, store, lease, row, source, attempt)? do
    return Ok(JanitorResult.Retained)
  end
  # The row stays pending if the write or completion acknowledgement fails.
  case retire_verified_settled_slot(store,
    secret,
    source.prefix,
    row.segment_no,
    source.response)? do
    Retirement.PayloadRetired ->
      let rows = Pg.query(conn,
        "SELECT public.loader_complete_retirement($1::bigint, $2::text) AS completed",
        ["#{row.ordinal}", attempt])?
      case rows do
        [result] when Map.get(result, "completed") == "t" -> Ok(JanitorResult.Retired)
        _ -> Err("retirement marker written without a completion acknowledgement")
      end
    Retirement.MarkerRetained -> Err("verified retirement returned no write acknowledgement")
  end
end

fn retire_on_connection(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ordinal :: Int) -> JanitorResult!String do
  case candidates(conn, store, lease, ordinal - 1, 1)? do
    [row] when row.ordinal == ordinal -> retire_candidate(conn, store, secret, lease, row)
    _ -> Ok(JanitorResult.Retained)
  end
end

## Own an autocommit connection so the admission is committed before the PUT.
pub fn retire_segment(database_url :: String,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ordinal :: Int) -> JanitorResult!String do
  if ordinal < 1 do
    return Err("invalid retirement ordinal")
  end
  let conn = Pg.connect(database_url)?
  let outcome = retire_on_connection(conn, store, secret, lease, ordinal)
  Pg.close(conn)
  outcome
end

fn sweep_candidates(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  rows :: List<Candidate>,
  cursor :: Int,
  deadline_ns :: Int) -> Int do
  if Process.shutdown_requested() || Monotonic.now_nanos() >= deadline_ns do
    return cursor
  end
  case rows do
    [] -> cursor
    row :: rest ->
      case retire_candidate(conn, store, secret, lease, row) do
        Ok(_) -> ()
        Err(reason) ->
          io_eprintln("loader: shard #{lease.shard_id}: retire ordinal #{row.ordinal}: #{reason}")
      end
      sweep_candidates(conn, store, secret, lease, rest, row.ordinal, deadline_ns)
  end
end

## Return the scan cursor even when an individual payload is retained or fails.
## Admission runs in autocommit and is durable before the conditional PUT.
pub fn sweep_retirements(database_url :: String,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  cursor :: Int) -> Int!String do
  let conn = Pg.connect(database_url)?
  let outcome = case candidates(conn, store, lease, cursor, 16) do
    Ok([]) -> Ok(0)
    Ok(rows) ->
      let deadline_ns = Monotonic.now_nanos() + 2_000_000_000
      Ok(sweep_candidates(conn, store, secret, lease, rows, cursor, deadline_ns))
    Err(reason) -> Err("could not list retirement candidates: #{reason}")
  end
  Pg.close(conn)
  outcome
end
