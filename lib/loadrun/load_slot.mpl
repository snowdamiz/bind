from LoadMeta import LoaderLease, SegmentClaim, renew_lease
from LoadPlan import PinnedSegment, SegmentInput, read_segment
from ObjectStore import ObjectStore, get_object_if_present
from Segment import DecodedSegment, SegmentDecodeError
from SigV4 import uri_encode
from StreamIdentity import claim_object_key, stream_key

fn get_claimed_segment(store :: ObjectStore,
  secret :: borrow SecretBytes,
  claim :: SegmentClaim) -> SegmentInput!String do
  let path = claim_object_key(claim)?
  let response = case get_object_if_present(store, secret, path, 16777216)? do
    Some(object) -> object
    None -> return Err("claimed slot is missing")
  end
  let declared = Map.get(response.headers, "x-amz-meta-bind-sha256")
  let write_id = Map.get(response.headers, "x-amz-meta-write-id")
  if Map.get(response.headers, "x-amz-meta-bind-slot") != "data"
    || write_id == ""
    || String.length(write_id) > 128
    || uri_encode(write_id, false) != write_id
    || declared != Crypto.sha256_hex(response.body_bytes) do
    return Err("claimed slot has invalid data metadata or SHA-256")
  end
  let key = stream_key(claim.shard_id, claim.gateway_id, claim.boot_id)?
  case read_segment(key, claim.segment_no, response.body_bytes) do
    Ok(segment)
    Err(InvalidCompression(_)) -> Err("claimed slot has invalid compression")
    Err(InvalidSegment(_)) -> Err("claimed slot has invalid segment metadata")
  end
end

fn claim_segment_input(store :: ObjectStore,
  secret :: borrow SecretBytes,
  claim :: SegmentClaim) -> SegmentInput!String do
  case get_claimed_segment(store, secret, claim) do
    Ok(segment)
    Err(reason) -> Err("segment #{claim.ordinal}: #{reason}")
  end
end

fn needs_quarantine(segment :: DecodedSegment) -> Bool do
  List.any(segment.batches,
    fn batch -> List.any(batch.records,
      fn record -> case record.disposition do
        BadRecord(_, _) -> true
        _ -> false
      end end) end)
end

fn collect_claimed_slots(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  claims :: List<SegmentClaim>,
  deadline_ns :: Int,
  count :: Int,
  collected :: List<SegmentInput>) -> List<SegmentInput>!String do
  if List.length(collected) > 0 && (count == 100000 || Monotonic.now_nanos() >= deadline_ns) do
    return Ok(List.reverse(collected))
  end
  case claims do
    [] -> Ok(List.reverse(collected))
    claim :: rest ->
      renew_lease(conn, lease, ttl_ms)?
      let segment = case claim_segment_input(store, secret, claim) do
        Ok(segment) -> segment
        Err(reason) ->
          if List.length(collected) == 0 do
            return Err(reason)
          end
          return Ok(List.reverse(collected))
      end
      if segment.decoded.rows > 100000 || needs_quarantine(segment.decoded) do
        if List.length(collected) == 0 do
          return Err("segment #{claim.ordinal} requires quarantine or operator resolution")
        end
        return Ok(List.reverse(collected))
      end
      if count + segment.decoded.rows > 100000 do
        return Ok(List.reverse(collected))
      end
      collect_claimed_slots(conn,
        store,
        secret,
        lease,
        ttl_ms,
        rest,
        deadline_ns,
        count + segment.decoded.rows,
        [segment] ++ collected)
  end
end

pub fn read_unpinned_slots(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  claims :: List<SegmentClaim>) -> List<SegmentInput>!String do
  collect_claimed_slots(conn,
    store,
    secret,
    lease,
    ttl_ms,
    claims,
    Monotonic.now_nanos() + 2000000000,
    0,
    [])
end

pub fn read_pinned_slots(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  members :: List<PinnedSegment>) -> List<SegmentInput>!String do
  let segments = for member in members do
    renew_lease(conn, lease, ttl_ms)?
    claim_segment_input(store,
      secret,
      SegmentClaim {
        shard_id: member.shard_id,
        gateway_id: member.gateway_id,
        boot_id: member.boot_id,
        segment_no: member.segment_no,
        ordinal: member.ordinal
      })?
  end
  Ok(segments)
end
