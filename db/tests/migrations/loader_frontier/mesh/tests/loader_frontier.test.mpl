from LoadPlanStore import snapshot_frontier

fn check_frontiers(conn :: borrow PgConn) -> Unit!String do
  case snapshot_frontier(conn, 1, 2)? do
    Some(frontier) ->
      assert_eq(frontier.first_rec_seq, Env.get("BIND_TEST_FIRST_REC_SEQ", ""))
      assert_eq(frontier.lower_units_settled, false)
    None -> return Err("missing shard 1 frontier")
  end
  case snapshot_frontier(conn, 2, 4)? do
    Some(frontier) ->
      assert_eq(frontier.first_rec_seq, Env.get("BIND_TEST_OTHER_REC_SEQ", ""))
      assert_eq(frontier.lower_units_settled, true)
    None -> return Err("missing shard 2 frontier")
  end
  case snapshot_frontier(conn, 2, 5)? do
    Some(_) -> Err("shard 2 has not pinned version 5")
    None -> Ok(())
  end
end

test("registry frontier returns exact UInt64 text and lower-unit readiness") do
  case Pg.connect(Env.get("BIND_TEST_WORKER_URL", "")) do
    Ok(conn) ->
      let result = check_frontiers(conn)
      Pg.close(conn)
      assert_eq(result, Ok(()))
    Err(error) -> panic(error)
  end
end
