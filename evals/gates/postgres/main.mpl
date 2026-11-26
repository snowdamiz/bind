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
  let result = Repo.transaction(pool,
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

fn observe(conn :: borrow PgConn, total :: Int) -> Unit!String do
  let sql = "SELECT count(*) AS backends, "
    <> "count(*) FILTER (WHERE a.state = 'idle in transaction') AS open_transactions, "
    <> "count(*) FILTER (WHERE s.ssl) AS tls, count(DISTINCT a.backend_xid::text) AS write_xids, "
    <> "(SELECT count(*) FROM gate_writes) AS visible_rows "
    <> "FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid) "
    <> "WHERE a.datname = current_database() AND a.usename = current_user AND a.pid <> pg_backend_pid()"
  let rows = Pg.query(conn, sql, [])?
  let row = List.head(rows)
  let backends = Map.get(row, "backends")
  let transactions = Map.get(row, "open_transactions")
  let tls = Map.get(row, "tls")
  let write_xids = Map.get(row, "write_xids")
  let visible = Map.get(row, "visible_rows")
  let observed = "OPEN backends=#{backends} transactions=#{transactions} tls=#{tls} write_xids=#{write_xids} visible_rows=#{visible}"
  println(observed)
  let expected = "#{total}"
  if backends == expected
    && transactions == expected
    && tls == expected
    && write_xids == expected
    && visible == "0" do
    Ok(())
  else
    Err("expected #{total} open TLS write transactions and zero visible rows")
  end
end

fn verify_concurrency(url :: String, total :: Int) -> Unit!String do
  let observer = Pg.connect(url)?
  let result = observe(observer, total)
  Pg.close(observer)
  result
end

actor coordinate(pool :: PoolHandle, url :: String, total :: Int) do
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
    let _ = verify_concurrency(url, total)?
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
  let pool = Pool.open(url, total, total, 10_000)?
  let _ = spawn(coordinate, pool, url, total)
  Ok(())
end

fn probe_pool(url :: String) -> Unit!String do
  let pool = Pool.open(url, 1, 1, 10_000)?
  Pool.close(pool)
  Ok(())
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
