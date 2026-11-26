from Listing import ListPage
from LoadMeta import (
  LoaderLease,
  OpenStream,
  RetirementProof,
  StreamKey,
  claim_segment,
  open_streams,
  renew_lease,
  retire_stream
)
from ObjectStore import ObjectStore, head_object_if_present, list_objects
from StreamFence import CloseOutcome, close_next, slot_key
from StreamIdentity import stream_key, discovery_stream_prefix

pub type StreamObservation do
  Idle
  Active
  Ended
end

struct ClaimPage do
  data :: List<Int>
  sealed :: Bool
end

fn slot_kind(store :: ObjectStore, secret :: borrow SecretBytes, path :: String) -> String!String do
  case head_object_if_present(store, secret, path)? do
    Some(response) ->
      if !Map.has_key(response.headers, "x-amz-meta-bind-slot") do
        return Err("listed stream slot lacks a kind")
      end
      Ok(Map.get(response.headers, "x-amz-meta-bind-slot"))
    None -> Err("listed stream slot is missing")
  end
end

fn inspect_page(store :: ObjectStore,
  secret :: borrow SecretBytes,
  prefix :: String,
  cursor :: Int) -> ClaimPage!String do
  let page :: ListPage = list_objects(store, secret, prefix, Some(slot_key(prefix, cursor)?), 32)?
  if page.truncated && List.length(page.keys) == 0 do
    return Err("truncated stream listing has no slots")
  end
  let numbers = for (index, path) in List.enumerate(page.keys) do
    let offset = index + 1
    if cursor > 9223372036854775807 - offset || path != slot_key(prefix, cursor + offset)? do
      return Err("noncontiguous stream listing")
    end
    cursor + offset
  end
  let data = for (path, number) in List.zip(page.keys, numbers) do
    case slot_kind(store, secret, path)? do
      "data" -> number
      "closed" ->
        if page.truncated || number != List.last(numbers) do
          return Err("stream has slots after its close marker")
        end
        return Ok(ClaimPage { data: List.take(numbers, List.length(numbers) - 1), sealed: true })
      _ -> return Err("invalid slot kind after durable claim cursor")
    end
  end
  Ok(ClaimPage { data: data, sealed: false })
end

fn seal_stream(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  stream :: OpenStream,
  key :: StreamKey,
  prefix :: String) -> StreamObservation!String do
  renew_lease(conn, lease, ttl_ms)?
  case close_next(store, secret, prefix, stream.loaded_through, lease.holder)? do
    CloseOutcome.DataBeforeClose(_) ->
      case stream.closed_segment_no do
        Some(_) -> Err("data follows a loaded closed trailer")
        None -> Ok(StreamObservation.Active)
      end
    CloseOutcome.StreamClosed(path) ->
      let proof = case stream.closed_segment_no do
        Some(number) -> RetirementProof.CleanClose(number)
        None -> RetirementProof.TerminalListing(stream.loaded_through, path)
      end
      retire_stream(conn, lease, key, proof)?
      Ok(StreamObservation.Ended)
  end
end

pub fn discover_stream(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  stream :: OpenStream,
  idle_expired :: Bool) -> StreamObservation!String do
  if stream.shard_id != lease.shard_id do
    return Err("loader lease and stream are on different shards")
  end
  let key = stream_key(stream.shard_id, stream.gateway_id, stream.boot_id)?
  let prefix = discovery_stream_prefix(key)?
  let page = inspect_page(store, secret, prefix, stream.claimed_through)?
  if Option.is_some(stream.closed_segment_no) && List.length(page.data) > 0 do
    return Err("data follows a loaded closed trailer")
  end
  for number in page.data do
    let _ = claim_segment(conn, lease, key, number)?
  end
  if List.length(page.data) > 0 || stream.loaded_through != stream.claimed_through do
    return Ok(StreamObservation.Active)
  end
  if page.sealed || Option.is_some(stream.closed_segment_no) || idle_expired do
    seal_stream(conn, store, secret, lease, ttl_ms, stream, key, prefix)
  else
    Ok(StreamObservation.Idle)
  end
end

fn observe_streams(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  streams :: List<OpenStream>,
  idle_since :: Map<String, Int>,
  next_idle :: Map<String, Int>) -> Map<String, Int> do
  case streams do
    [] -> next_idle
    stream :: rest ->
      let identity = "#{stream.gateway_id}/#{stream.boot_id}"
      let now = Monotonic.now_nanos()
      let since = if Map.has_key(idle_since, identity) do
        Map.get(idle_since, identity)
      else
        now
      end
      let next_idle = case discover_stream(conn,
        store,
        secret,
        lease,
        ttl_ms,
        stream,
        now - since >= 120_000_000_000) do
        Ok(StreamObservation.Idle) -> Map.put(next_idle, identity, since)
        Ok(_) -> next_idle
        Err(reason) ->
          io_eprintln("loader: shard #{lease.shard_id} stream #{identity}: #{reason}")
          next_idle
      end
      observe_streams(conn, store, secret, lease, ttl_ms, rest, idle_since, next_idle)
  end
end

## Track four missed 30-second heartbeats using this holder's monotonic clock.
## Only consecutive successful empty observations can start or keep a timer.
pub fn poll_streams(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  idle_since :: Map<String, Int>) -> Map<String, Int>!String do
  let streams = open_streams(conn, lease.shard_id)?
  Ok(observe_streams(conn, store, secret, lease, ttl_ms, streams, idle_since, Map.new()))
end
