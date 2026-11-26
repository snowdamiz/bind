from LoadJanitor import sweep_retirements
from HostedLoad import HostedMatchers, start_hosted_matchers, stop_hosted_matchers
from LeaseWatchdog import start_lease_watchdog
from LoadMeta import LoaderLease, acquire_lease, renew_lease
from LoadRun import process_claimed_load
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
  hosted_fixture :: Bool
  retire_payloads :: Bool
end

fn run_connection(conn :: borrow PgConn,
  config :: ShardConfig,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  holder :: String,
  request_writes :: Bool,
  matchers :: Option<HostedMatchers>,
  held :: Option<LoaderLease>,
  idle_since :: Map<String, Int>,
  retirement_cursor :: Int) -> Unit!String do
  if Process.shutdown_requested() do
    return Ok(())
  end
  let ttl_ms = 30000
  let shard = config.shard_id
  let held = case held do
    Some(lease) ->
      renew_lease(conn, lease, ttl_ms)?
      Some(lease)
    None -> acquire_lease(conn, shard, holder, ttl_ms)?
  end
  let (idle_since, retirement_cursor) = case held do
    Some(lease) ->
      let observed = poll_streams(conn, store, secret, lease, ttl_ms, idle_since)?
      if request_writes && !Process.shutdown_requested() do
        renew_lease(conn, lease, ttl_ms)?
        case process_claimed_load(conn, store, secret, lease, ttl_ms, matchers) do
          Ok(_) -> ()
          Err(reason) -> io_eprintln("loader: shard #{shard}: #{reason}")
        end
      end
      let cursor = if config.retire_payloads && !Process.shutdown_requested() do
        renew_lease(conn, lease, ttl_ms)?
        case sweep_retirements(config.database_url, store, secret, lease, retirement_cursor) do
          Ok(next_cursor) -> next_cursor
          Err(reason) ->
            io_eprintln("loader: shard #{shard}: retirement sweep: #{reason}")
            retirement_cursor
        end
      else
        retirement_cursor
      end
      (observed, cursor)
    None -> (Map.new(), 0)
  end
  Timer.sleep(1000)
  run_connection(conn,
    config,
    store,
    secret,
    holder,
    request_writes,
    matchers,
    held,
    idle_since,
    retirement_cursor)
end

fn run_store(config :: ShardConfig,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  holder :: String,
  request_writes :: Bool,
  matchers :: Option<HostedMatchers>) do
  while !Process.shutdown_requested() do
    case Pg.connect(config.database_url) do
      Ok(conn) ->
        let outcome = run_connection(conn,
          config,
          store,
          secret,
          holder,
          request_writes,
          matchers,
          None,
          Map.new(),
          0)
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

fn run_with_matchers(config :: ShardConfig,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  holder :: String,
  request_writes :: Bool) -> Unit!String do
  let matchers = if config.hosted_fixture do
    Some(start_hosted_matchers(config.database_url)?)
  else
    None
  end
  start_lease_watchdog(config.database_url, config.shard_id, holder)
  run_store(config, store, secret, holder, request_writes, matchers)
  case matchers do
    Some(cache) -> stop_hosted_matchers(cache)
    None -> ()
  end
  Ok(())
end

pub fn run_shard(config :: ShardConfig, request_writes :: Bool) -> Unit!String do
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
      let outcome = run_with_matchers(config, store, secret, holder, request_writes)
      Secret.destroy(secret)
      outcome
    Err(_) -> Err("invalid object-store signing key")
  end
  close_store(store)
  result
end
