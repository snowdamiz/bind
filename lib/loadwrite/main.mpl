from LoadWrite import DispatchConfig, dispatch_next
from WriteReplica import ReplicaCredentials, require_direct_transport

fn dispatcher_loop(url :: String, config :: DispatchConfig, last_shard :: Int) -> Unit do
  if Process.shutdown_requested() do
    return ()
  end
  let next = case dispatch_next(url, config, last_shard) do
    Ok(shard) -> shard
    Err(reason) ->
      io_eprintln("loader dispatcher: #{reason}")
      -1
  end
  Timer.sleep(250)
  dispatcher_loop(url, config, next)
end

pub fn run_dispatcher() -> Unit!String do
  require_direct_transport()?
  let url = Env.get("BIND_WRITE_DATABASE_URL", "")
  let incarnation = Env.get("BIND_WRITE_TARGET_INCARNATION", "")
  let generation = Env.get_int("BIND_WRITE_INGRESS_GENERATION", 0)
  let reader = Env.get("BIND_WRITE_READER_PASSWORD", "")
  let writer = Env.get("BIND_WRITE_WRITER_PASSWORD", "")
  if url == ""
    || incarnation == ""
    || generation < 1
    || reader == ""
    || writer == ""
    || reader == writer do
    return Err("the write dispatcher requires a target, generation, PostgreSQL role and distinct ClickHouse credentials")
  end
  let config = DispatchConfig {
    incarnation: incarnation,
    ingress_generation: generation,
    credentials: ReplicaCredentials { reader_password: reader, writer_password: writer }
  }
  Process.install_shutdown_signals()
  dispatcher_loop(url, config, -1)
  Ok(())
end

fn main() do
  case run_dispatcher() do
    Ok(_) -> ()
    Err(reason) ->
      io_eprintln("loader dispatcher: #{reason}")
      Process.exit(1)
  end
end
