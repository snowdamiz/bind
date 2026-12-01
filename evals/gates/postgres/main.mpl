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

fn await_observation(markers :: String, total :: Int) -> Unit!String do
  // The host's independent psql transaction must see all writes in flight
  // before it allows any actor to commit.
  let _ = File.write(markers <> "/ready.tmp", "#{total}")?
  let _ = File.rename(markers <> "/ready.tmp", markers <> "/ready")?
  let started = Monotonic.now_nanos()
  while !File.exists(markers <> "/release") do
    if Monotonic.now_nanos() - started > 30_000_000_000 do
      return Err("timed out waiting for PostgreSQL observation")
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
    let _ = await_observation(markers, total)?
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
  report_result(result)
end

fn run_gate(url :: String) -> Unit!String do
  let total = 200
  let markers = Env.get("BIND_POSTGRES_GATE_MARKERS", "")
  if markers == "" do
    return Err("missing PostgreSQL observation directory")
  end
  let pool = Pool.open(url, total, total, 10_000)?
  let _ = spawn(coordinate, pool, markers, total)
  Ok(())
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
