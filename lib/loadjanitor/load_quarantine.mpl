from LoadMeta import LoaderLease, SegmentClaim
from JanitorSlot import SourceSlot, read_source, store_identity
from ObjectStore import (
  ConditionalPut,
  ObjectStore,
  WriteCondition,
  get_object_if_present,
  put_object_conditionally
)
from Record import encode_record
from Segment import DecodedSegment, IndexedRecord, decode_segment

pub type QuarantineInspection do
  ReadableSegment(DecodedSegment, Int)
  WholeObjectQuarantined
end

fn record_receipt(conn :: borrow PgConn,
  store :: ObjectStore,
  lease :: LoaderLease,
  claim :: SegmentClaim,
  source :: SourceSlot,
  index :: Int,
  kind :: String,
  key :: String,
  digest :: String,
  evidence :: String) -> Bool!String do
  let rows = Pg.query(conn,
    "SELECT public.loader_record_quarantine($1::text, $2::integer, $3::bigint, $4::text, "
      <> "$5::bigint, $6::text, $7::text, $8::bigint, $9::text, $10::integer, $11::text, $12::text, "
      <> "$13::text, $14::text) AS recorded",
    [
      store_identity(store),
      "#{claim.shard_id}",
      "#{lease.epoch}",
      lease.holder,
      "#{claim.ordinal}",
      claim.gateway_id,
      claim.boot_id,
      "#{claim.segment_no}",
      source.wire_sha256,
      "#{index}",
      kind,
      key,
      digest,
      evidence
    ])?
  case rows do
    [row] -> Ok(Map.get(row, "recorded") == "t")
    _ -> Err("quarantine receipt did not return a result")
  end
end

fn row_copy(store :: ObjectStore,
  secret :: borrow SecretBytes,
  key :: String,
  body :: Bytes) -> Unit!String do
  case put_object_conditionally(store, secret, key, body, WriteCondition.CreateOnly, [])? do
    ConditionalPut.Stored -> Ok(())
    ConditionalPut.PreconditionFailed ->
      case get_object_if_present(store, secret, key, Bytes.length(body) + 1)? do
        Some(copy) when copy.body_bytes == body -> Ok(())
        _ -> Err("quarantine copy does not match the recorded row")
      end
  end
end

fn save_row(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  claim :: SegmentClaim,
  source :: SourceSlot,
  index :: Int,
  body :: Bytes,
  kind :: String,
  evidence :: String) -> Unit!String do
  let key = "quarantine/#{source.key}/#{source.wire_sha256}/row-#{index}.bin"
  let recorded = record_receipt(conn,
    store,
    lease,
    claim,
    source,
    index,
    kind,
    key,
    Crypto.sha256_hex(body),
    evidence)?
  if recorded do
    io_eprintln("loader quarantine: shard #{claim.shard_id} segment #{claim.ordinal} row #{index} (#{kind})")
  end
  row_copy(store, secret, key, body)
end

fn inspect(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  claim :: SegmentClaim) -> QuarantineInspection!String do
  let source = read_source(store, secret, claim)?
  case decode_segment(source.response.body_bytes) do
    Err(InvalidCompression(reason)) ->
      if reason != "ZSTD_DECODE_FAILED" do
        return Err("unclassified compression failure: #{reason}")
      end
      let recorded = record_receipt(conn,
        store,
        lease,
        claim,
        source,
        -1,
        "compression",
        source.key,
        source.wire_sha256,
        reason)?
      if recorded do
        io_eprintln("loader quarantine: shard #{claim.shard_id} segment #{claim.ordinal} (compression)")
      end
      Ok(QuarantineInspection.WholeObjectQuarantined)
    Err(InvalidSegment(reason)) -> Err("ambiguous segment framing: #{reason}")
    Ok(decoded) ->
      let damaged = for batch in decoded.batches do
        for row in batch.records do
          case row.disposition do
            BadRecord(body, _) ->
              save_row(conn,
                store,
                secret,
                lease,
                claim,
                source,
                row.index,
                body,
                "decode",
                "segment decoder")?
              1
            ValidRecord(_) -> 0
          end
        end
      end
      let count = List.reduce(List.flatten(damaged), 0, fn total, n -> total + n end)
      Ok(QuarantineInspection.ReadableSegment(decoded, count))
  end
end

## Use ahead of planning a claimed segment. A decode receipt preserves the
## original slot and the bad row keeps its original position in the result.
## A whole-object receipt points to the retained original compressed object.
pub fn inspect_claim(database_url :: String,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  claim :: SegmentClaim) -> QuarantineInspection!String do
  if lease.shard_id != claim.shard_id do
    return Err("claim and quarantine lease must name the same shard")
  end
  let conn = Pg.connect(database_url)?
  let outcome = inspect(conn, store, secret, lease, claim)
  Pg.close(conn)
  outcome
end

fn save_insert_rejection(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  claim :: SegmentClaim,
  record_index :: Int,
  evidence :: String) -> Unit!String do
  let source = read_source(store, secret, claim)?
  let decoded = case decode_segment(source.response.body_bytes) do
    Ok(decoded) -> decoded
    Err(_) -> return Err("insert rejection requires a readable segment")
  end
  for batch in decoded.batches do
    let offset = record_index - batch.first_record_index
    if offset >= 0 && offset < List.length(batch.records) do
      let row :: IndexedRecord = List.get(batch.records, offset)
      case row.disposition do
        ValidRecord(record) ->
          return save_row(conn,
            store,
            secret,
            lease,
            claim,
            source,
            row.index,
            Bytes.from_utf8(encode_record(record)?),
            "insert",
            evidence)
        BadRecord(_, _) -> return Err("insert rejection requires a decoded record")
      end
    end
  end
  Err("insert rejection index is outside the segment")
end

## Accept operator or dispatcher evidence of an isolated, deterministic
## rejection with a terminal no-write outcome. This records evidence only.
pub fn record_insert_rejection(database_url :: String,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  claim :: SegmentClaim,
  record_index :: Int,
  evidence :: String) -> Unit!String do
  if lease.shard_id != claim.shard_id
    || record_index < 0
    || record_index >= 16777216
    || String.trim(evidence) == "" do
    return Err("insert rejection requires the exact shard, row and terminal evidence")
  end
  let conn = Pg.connect(database_url)?
  let outcome = save_insert_rejection(conn, store, secret, lease, claim, record_index, evidence)
  Pg.close(conn)
  outcome
end
