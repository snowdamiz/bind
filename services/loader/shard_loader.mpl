from LoadMeta import LoaderLease, acquire_lease, renew_lease
from ObjectStore import ObjectStore, close_store, open_store
from SigV4 import signing_key
from StreamDiscovery import poll_streams

pub struct ShardConfig do
  shard_id :: Int
  database_url :: String
  host :: String
  bucket :: String
  region :: String
  access_key :: String
  secret_key :: String
  use_tls :: Bool
end

## The processor owns its connections and load transaction. It reads
## LoadMeta.pending_segments in ordinal order, addresses each object with
## StreamIdentity.claim_object_key, and commits under the supplied lease epoch.
pub type LoadProcessor = Fun(LoaderLease) -> Unit!String

fn run_connection(conn :: borrow PgConn,
  shard :: Int,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  holder :: String,
  processor :: LoadProcessor,
  held :: Option<LoaderLease>,
  idle_since :: Map<String, Int>) -> Unit!String do
  if Process.shutdown_requested() do
    return Ok(())
  end
  let ttl_ms = 30000
  let held = case held do
    Some(lease) ->
      renew_lease(conn, lease, ttl_ms)?
      Some(lease)
    None -> acquire_lease(conn, shard, holder, ttl_ms)?
  end
  let idle_since = case held do
    Some(lease) ->
      let observed = poll_streams(conn, store, secret, lease, ttl_ms, idle_since)?
      if !Process.shutdown_requested() do
        renew_lease(conn, lease, ttl_ms)?
        processor(lease)?
      end
      observed
    None -> Map.new()
  end
  Timer.sleep(1000)
  run_connection(conn, shard, store, secret, holder, processor, held, idle_since)
end

fn run_store(config :: ShardConfig,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  holder :: String,
  processor :: LoadProcessor) do
  while !Process.shutdown_requested() do
    case Pg.connect(config.database_url) do
      Ok(conn) ->
        let outcome = run_connection(conn,
          config.shard_id,
          store,
          secret,
          holder,
          processor,
          None,
          Map.new())
        Pg.close(conn)
        case outcome do
          Err(reason) -> io_eprintln("loader: shard #{config.shard_id}: #{reason}")
          Ok(_) -> ()
        end
      Err(_) -> io_eprintln("loader: shard #{config.shard_id}: PostgreSQL unavailable")
    end
    if !Process.shutdown_requested() do
      Timer.sleep(1000)
    end
  end
end

pub fn run_shard(config :: ShardConfig, processor :: LoadProcessor) -> Unit!String do
  let holder = case Crypto.random_bytes(32) do
    Ok(bytes) -> Bytes.to_hex(bytes)
    Err(_) -> return Err("cannot create a loader lease holder")
  end
  let store = open_store(config.host,
    config.bucket,
    config.region,
    config.access_key,
    config.use_tls)?
  let result = case signing_key(config.secret_key) do
    Ok(secret) ->
      run_store(config, store, secret, holder, processor)
      Secret.destroy(secret)
      Ok(())
    Err(_) -> Err("invalid object-store signing key")
  end
  close_store(store)
  result
end
