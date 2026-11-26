from Bindings.NotifyNative import lease_clock, notify_lease

fn watch_connection(conn :: borrow PgConn,
  shard :: Int,
  holder :: String,
  ready_sent :: Int) -> Int do
  if Process.shutdown_requested() do
    return ready_sent
  end
  let started_ns = lease_clock()
  let rows = case Pg.query(conn,
    "SELECT remaining_ns FROM public.loader_confirm_lease($1::integer, $2::text) AS lease(remaining_ns) "
      <> "WHERE remaining_ns > 0",
    ["#{shard}", holder]) do
    Ok(rows) -> rows
    Err(_) -> return ready_sent
  end
  let ready_sent = case rows do
    [row] ->
      case String.to_int(Map.get(row, "remaining_ns")) do
        Some(remaining_ns) ->
          if Process.shutdown_requested() do
            return ready_sent
          end
          let sent = notify_lease(started_ns, remaining_ns, ready_sent)
          if sent < 0 do
            io_eprintln("loader: shard #{shard}: systemd notification failed")
            ready_sent
          else
            sent
          end
        None -> ready_sent
      end
    _ -> ready_sent
  end
  Timer.sleep(1000)
  watch_connection(conn, shard, holder, ready_sent)
end

fn watch(database_url :: String, shard :: Int, holder :: String, ready_sent :: Int) do
  if Process.shutdown_requested() do
    return ()
  end
  let ready_sent = case Pg.connect(database_url) do
    Ok(conn) ->
      let ready_sent = watch_connection(conn, shard, holder, ready_sent)
      Pg.close(conn)
      ready_sent
    Err(_) -> ready_sent
  end
  Timer.sleep(1000)
  watch(database_url, shard, holder, ready_sent)
end

actor watch_lease(database_url :: String, shard :: Int, holder :: String) do
  watch(database_url, shard, holder, 0)
end

pub fn start_lease_watchdog(database_url :: String, shard :: Int, holder :: String) do
  if Env.get("NOTIFY_SOCKET", "") != "" do
    let _ = spawn(watch_lease, database_url, shard, holder)
  end
end
