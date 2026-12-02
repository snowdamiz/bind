type TransactionCommand do
  Commit
end

type TransactionEvent do
  Ready(worker :: Pid<TransactionCommand>)
  Finished(id :: Int, elapsed_ns :: Int, result :: Result<Int, String>)
end

actor transact(pool :: PoolHandle, id :: Int, coordinator :: Pid<TransactionEvent>) do
  let worker = self()
  let started = Monotonic.now_nanos()
  let result :: Result<Int, String> = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let affected = Pg.execute(conn, "INSERT INTO gate_writes (id) VALUES ($1)", ["#{id}"])?
      if affected != 1 do
        Err("insert affected #{affected} rows")
      else
        let waiting = Monotonic.now_nanos()
        if send(coordinator, Ready(worker)) != 0 do
          Err("could not report ready")
        else
          receive do
            Commit -> Ok(Monotonic.now_nanos() - waiting)
            after 60_000 -> Err("timed out waiting to commit")
          end
        end
      end
    end)
  let elapsed = Monotonic.now_nanos() - started
  let _ = send(coordinator, Finished(id, elapsed, result))
  ()
end

fn publish_marker(path :: String, value :: String) -> Unit!String do
  let _ = File.write(path <> ".tmp", value)?
  let _ = File.rename(path <> ".tmp", path)?
  Ok(())
end

fn await_marker(path :: String, timeout_ns :: Int, error :: String) -> Unit!String do
  let started = Monotonic.now_nanos()
  while !File.exists(path) do
    if Monotonic.now_nanos() - started > timeout_ns do
      return Err(error)
    end
    Timer.sleep(10)
  end
  Ok(())
end

actor coordinate(pool :: PoolHandle, markers :: String, total :: Int) do
  let coordinator = self()
  let run = fn() do
    for id in 1..(total + 1) do
      spawn(transact, pool, id, coordinator)
    end
    let workers = for _ in 0..total do
      let ready = receive do
        Ready(worker) -> Ok(worker)
        Finished(id, _, Err(error)) -> Err("transaction #{id}: #{error}")
        Finished(id, _, Ok(_)) -> Err("transaction #{id} committed before release")
        after 60_000 -> Err("timed out waiting for transactions to open")
      end
      ready?
    end
    # The independent native PostgreSQL census must precede all commits.
    let _ = publish_marker(markers <> "/ready", "#{total}")?
    let _ = await_marker(markers <> "/release",
      30_000_000_000,
      "timed out waiting for PostgreSQL observation")?
    for worker in workers do
      let release = if send(worker, Commit) == 0 do
        Ok(())
      else
        Err("could not release a transaction")
      end
      release?
    end
    for _ in 0..total do
      let commit = receive do
        Finished(id, elapsed, Ok(waiting)) ->
          println("COMMIT #{id} #{elapsed} #{elapsed - waiting}")
          Ok(())
        Finished(id, _, Err(error)) -> Err("transaction #{id}: #{error}")
        Ready(_) -> Err("unexpected transaction at commit barrier")
        after 60_000 -> Err("timed out waiting for commits")
      end
      commit?
    end
    Ok(())
  end
  let result = run()
  Pool.close(pool)
  case result do
    Ok(()) -> report_result(publish_marker(markers <> "/finished", "#{total}"))
    Err(error) -> report_result(Err(error))
  end
end

fn run_gate(url :: String) -> Unit!String do
  let total = 200
  let markers = Env.get("BIND_POSTGRES_GATE_MARKERS", "")
  if markers == "" do
    return Err("missing PostgreSQL observation directory")
  end
  let pool = Pool.open(url, total, total, 10_000)?
  let _ = spawn(coordinate, pool, markers, total)
  # Returning from main starts scheduler shutdown, which can end an idle
  # actor's receive even before its mailbox timeout. Keep main alive until
  # the coordinator has collected every commit and closed the pool.
  await_marker(markers <> "/finished",
    190_000_000_000,
    "timed out waiting for transaction coordinator completion")
end

fn probe_pool(url :: String) -> Unit!String do
  case Pool.open(url, 1, 1, 10_000) do
    Ok(pool) ->
      Pool.close(pool)
      Ok(())
    Err(error) -> Err("pool probe: " <> error)
  end
end

fn report_result(result :: Unit!String) do
  case result do
    Ok(()) -> ()
    Err(error) ->
      println("FAIL #{error}")
      Process.exit(1)
  end
end

fn main() do
  let url = Env.get("BIND_POSTGRES_GATE_URL", "")
  if Env.get("BIND_POSTGRES_GATE_PROBE", "") == "1" do
    report_result(probe_pool(url))
  else
    report_result(run_gate(url))
  end
end
