from LoadMeta import (
  LoaderLease,
  OpenStream,
  StreamKey,
  mark_segment_loaded,
  open_streams,
  pending_segments
)
from ObjectStore import ObjectStore, close_store, get_object, open_store
from SigV4 import signing_key
from StreamDiscovery import StreamObservation, discover_stream
from StreamFence import AppendOutcome, CloseOutcome, append_next, close_next
from StreamIdentity import claim_object_key, stream_key, discovery_stream_prefix

fn integer(text :: String) -> Int!String do
  case String.to_int(text) do
    Some(value) -> Ok(value)
    None -> Err("expected integer")
  end
end

fn discover(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  key :: StreamKey,
  lease :: LoaderLease,
  idle_expired :: Bool) -> String!String do
  let streams = open_streams(conn, key.shard_id)?
  let stream = case List.find(streams,
    fn(stream :: OpenStream) do stream.gateway_id == key.gateway_id
      && stream.boot_id == key.boot_id end) do
    Some(stream) -> stream
    None -> return Err("missing open test stream")
  end
  case discover_stream(conn, store, secret, lease, 120000, stream, idle_expired)? do
    StreamObservation.Idle -> Ok("IDLE")
    StreamObservation.Active -> Ok("ACTIVE")
    StreamObservation.Ended -> Ok("ENDED")
  end
end

fn settle(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ordinal :: Int,
  flush :: Int,
  closed :: Bool) -> String!String do
  let pending = pending_segments(conn, lease.shard_id, 100)?
  for claim in pending do
    if claim.ordinal == ordinal do
      let path = claim_object_key(claim)?
      if get_object(store, secret, path, 65536)? != Bytes.from_utf8("fixture segment") do
        return Err("test object bytes do not match")
      end
      mark_segment_loaded(conn, lease, ordinal, flush, closed)?
      return Ok("SETTLED")
    end
  end
  Err("missing pending claim")
end

fn database_command(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  args :: List<String>) -> String!String do
  case args do
    ["discover", shard, gateway, boot, holder, epoch, idle] ->
      let shard = integer(shard)?
      let key = stream_key(shard, gateway, boot)?
      let lease = LoaderLease { shard_id: shard, holder: holder, epoch: integer(epoch)? }
      discover(conn, store, secret, key, lease, idle == "true")
    ["settle", shard, holder, epoch, ordinal, flush, closed] ->
      let lease = LoaderLease { shard_id: integer(shard)?, holder: holder, epoch: integer(epoch)? }
      settle(conn, store, secret, lease, integer(ordinal)?, integer(flush)?, closed == "true")
    _ -> Err("unsupported test driver command")
  end
end

fn command(store :: ObjectStore,
  secret :: borrow SecretBytes,
  args :: List<String>) -> String!String do
  case args do
    ["append", shard, gateway, boot, previous] ->
      let prefix = discovery_stream_prefix(stream_key(integer(shard)?, gateway, boot)?)?
      case append_next(store,
        secret,
        prefix,
        integer(previous)?,
        "write-#{previous}",
        Bytes.from_utf8("fixture segment"))? do
        AppendOutcome.Appended(_) -> Ok("APPENDED")
        AppendOutcome.Reconciled(_) -> Ok("RECONCILED")
        AppendOutcome.SlotOccupied -> Ok("OCCUPIED")
      end
    ["seal", shard, gateway, boot, settled] ->
      let prefix = discovery_stream_prefix(stream_key(integer(shard)?, gateway, boot)?)?
      case close_next(store, secret, prefix, integer(settled)?, "test-close")? do
        CloseOutcome.StreamClosed(_) -> Ok("SEALED")
        CloseOutcome.DataBeforeClose(_) -> Err("data beats test seal")
      end
    _ ->
      let conn = Pg.connect(Env.get("BIND_LOADER_DATABASE_URL", ""))?
      let result = database_command(conn, store, secret, args)
      Pg.close(conn)
      result
  end
end

fn run() -> String!String do
  let store = open_store(Env.get("BIND_OBJECT_STORE_HOST", ""),
    Env.get("BIND_OBJECT_STORE_BUCKET", ""),
    "us-east-1",
    Env.get("BIND_OBJECT_STORE_ACCESS_KEY", ""),
    false)?
  case signing_key(Env.get("BIND_OBJECT_STORE_SECRET_KEY", "")) do
    Ok(secret) ->
      let result = command(store, secret, List.drop(Env.args(), 1))
      Secret.destroy(secret)
      close_store(store)
      result
    Err(_) ->
      close_store(store)
      Err("cannot make test signing key")
  end
end

fn main() do
  case run() do
    Ok(output) -> println(output)
    Err(error) ->
      io_eprintln(error)
      Process.exit(1)
  end
end
