from LoadMeta import StreamKey, register_stream, acquire_lease
from LoadPlan import (
  WriteTarget,
  PartObservation,
  PartRecovery,
  Projection,
  LoadTable,
  rec_seq,
  read_segment,
  bind_inputs,
  plan_unit,
  reconcile_part,
  table_text
)
from LoadPlanStore import (
  active_unit,
  pin_unit,
  snapshot_frontier,
  select_batches,
  prepare_unit,
  unmarked_parts,
  chunk_spans,
  check_write_lease,
  mark_chunk,
  check_finish
)
from Segment import SegmentBatch, encode_segment, SegmentDecodeError
from Record import RawRecord, decode_segment_record

fn fixture(project_id :: Int, ts :: Int) -> RawRecord!String do
  decode_segment_record("{\"project_id\":#{project_id},\"ts\":#{ts},"
    <> """"env":"prod","service":"test","release":"r1","observed_ts":1,"severity":3,"attrs":{},"body":"log"}""")
end

fn batch(project_id :: Int, id :: String, records :: List<RawRecord>) -> SegmentBatch do
  SegmentBatch { project_id: project_id, batch_id: id, records: records }
end

fn project(snapshot :: Int, ordinal :: Int, index :: Int, row :: RawRecord) -> Projection!String do
  let id = rec_seq(ordinal, index)?
  let event = if index == 1 do
    None
  else
    Some("event:#{id}")
  end
  Ok(Projected("snapshot:#{snapshot}/project:#{row.project_id}/id:#{id}", event))
end

fn exercise(gateway :: borrow PgConn, conn :: borrow PgConn) -> Unit!String do
  let shard = 20
  let slow = StreamKey { shard_id: shard, gateway_id: "slow", boot_id: "boot" }
  let fast = StreamKey { shard_id: shard, gateway_id: "fast", boot_id: "boot" }
  let day = 86400000000000
  let _ = register_stream(gateway, fast)?
  let fast_flush = register_stream(gateway, slow)? + day
  let slow_flush = fast_flush + 2 * day
  let lease = case acquire_lease(conn, shard, "first", 120000)? do
    Some(lease) -> lease
    None -> return Err("failed to claim test lease")
  end
  let spanning = for index in 0..20 do
    fixture(1, fast_flush - index * day)?
  end
  let first = encode_segment(fast_flush,
    false,
    [batch(1, "spanning", spanning), batch(1, "reused", [fixture(1, fast_flush + day)?])],
    [])?
  let second = encode_segment(slow_flush,
    false,
    [
      batch(1, "reused", [fixture(1, slow_flush)?]),
      batch(1,
        "boundaries",
        [
          fixture(1, slow_flush - 90 * day)?,
          fixture(1, slow_flush - 90 * day - 1)?,
          fixture(1, slow_flush + day + 1)?
        ]),
      batch(2, "reused", [fixture(2, slow_flush - 7 * day)?, fixture(2, slow_flush - 7 * day - 1)?])
    ],
    [])?
  let a = case read_segment(fast, 1, first) do
    Ok(a) -> a
    _ -> return Err("failed to decode first test segment")
  end
  let b = case read_segment(slow, 1, second) do
    Ok(b) -> b
    _ -> return Err("failed to decode second test segment")
  end
  let retention = Map.put(Map.put(Map.new(), 1, 365), 2, 7)
  let pin = pin_unit(conn, lease, 19, retention, [a, b])?
  assert_eq(pin.original_rows, 27)
  assert_eq(pin.snapshot_version, 19)
  assert_eq(pin.target_incarnation, None)
  assert_eq(pin_unit(conn, lease, 19, retention, [a, b])?.first_ordinal, pin.first_ordinal)
  assert_eq(snapshot_frontier(conn, shard, 17)?, Some(rec_seq(pin.first_ordinal, 0)?))
  assert_eq(snapshot_frontier(conn, shard, 20)?, None)
  assert(Result.is_err(bind_inputs(pin, [b, a])))
  let decoded = bind_inputs(pin, [a, b])?
  let unit = select_batches(conn, lease, decoded)?
  let plan = plan_unit(unit, project)?
  assert_eq(List.length(plan.rows), 23)
  assert_eq(plan.duplicate_rows, 1)
  assert_eq(plan.too_old_rows, 2)
  assert_eq(plan.too_new_rows, 1)
  let last = List.last(plan.rows)
  assert_eq(last.record_index, 4)
  assert_eq(last.ts, slow_flush - 7 * day)
  let target = WriteTarget { first_ordinal: pin.first_ordinal, incarnation: "initial" }
  prepare_unit(conn, lease, target, plan)?
  prepare_unit(conn, lease, target, plan)?
  let resumed = case active_unit(conn, shard)? do
    Some(unit) -> unit
    None -> return Err("prepared unit disappeared")
  end
  assert_eq(resumed.target_incarnation, Some("initial"))
  let spans = chunk_spans(conn, shard, target, 0)?
  assert_eq(List.length(spans), 2)
  assert_eq(List.head(spans).first_rec_seq, rec_seq(pin.first_ordinal, 0)?)
  assert_eq(List.head(spans).last_rec_seq, rec_seq(pin.first_ordinal, 20)?)
  let last_span = List.last(spans)
  assert_eq(last_span.last_rec_seq, rec_seq(last.ordinal, 5)?)
  assert_eq(List.length(chunk_spans(conn, shard, target, 1)?), 0)
  let parts = unmarked_parts(conn, shard, target)?
  let logs = List.filter(parts, fn p -> table_text(p.key.table_name) == "logs" end)
  let events = List.filter(parts, fn p -> table_text(p.key.table_name) == "events" end)
  assert_eq(List.length(logs), 22)
  let first_row = List.head(List.head(logs).rows)
  assert_eq(first_row.ts_ns, slow_flush - 90 * day)
  assert_eq(first_row.project_id, 1)
  assert_eq(List.reduce(logs, 0, fn count, part -> count + List.length(part.rows) end), 23)
  assert_eq(List.reduce(events, 0, fn count, part -> count + List.length(part.rows) end), 21)
  let observed_logs = for part in logs do
    check_write_lease(conn, lease, target, part.key)?
    let ids = List.map(part.rows, fn row -> row.rec_seq end)
    case reconcile_part(shard, target, part, [])? do
      Repair(token, rows) ->
        assert_eq(String.length(token), 64)
        assert_eq(List.map(rows, fn row -> row.rec_seq end), ids)
      _ -> assert(false)
    end
    assert(Result.is_err(reconcile_part(shard, target, part, ids ++ ids)))
    assert(Result.is_err(reconcile_part(shard, target, part, ["42"])))
    case reconcile_part(shard, target, part, ids)? do
      AlreadyPresent(observation) -> observation
      _ -> return Err("complete part did not reconcile")
    end
  end
  assert(Result.is_err(mark_chunk(conn, lease, target, 0, Logs, List.tail(observed_logs))))
  assert(Result.is_err(check_finish(conn, lease, target)))
  mark_chunk(conn, lease, target, 0, Logs, observed_logs)?
  mark_chunk(conn, lease, target, 0, Logs, observed_logs)?
  assert(Result.is_err(check_write_lease(conn, lease, target, List.head(logs).key)))
  let replay_parts = unmarked_parts(conn, shard, target)?
  assert_eq(List.length(replay_parts), List.length(events))
  let observed_events = for part in replay_parts do
    let ids = List.map(part.rows, fn row -> row.rec_seq end)
    let present = List.take(ids, 1)
    let missing = List.tail(ids)
    if List.length(missing) > 0 do
      case reconcile_part(shard, target, part, present)? do
        Repair(token, rows) ->
          assert_eq(List.map(rows, fn row -> row.rec_seq end), missing)
          let fresh_target = WriteTarget {
            first_ordinal: pin.first_ordinal,
            incarnation: "restored"
          }
          case reconcile_part(shard, fresh_target, part, present)? do
            Repair(other_token, _) -> assert(token != other_token)
            _ -> assert(false)
          end
        _ -> assert(false)
      end
    end
    case reconcile_part(shard, target, part, List.reverse(ids))? do
      AlreadyPresent(observation) -> observation
      _ -> return Err("full events part did not reconcile")
    end
  end
  mark_chunk(conn, lease, target, 0, Events, observed_events)?
  check_finish(conn, lease, target)?
  assert_eq(List.length(unmarked_parts(conn, shard, target)?), 0)
  Ok(())
end

fn run() -> Unit!String do
  let gateway = Pg.connect(Env.get("BIND_TEST_GATEWAY_URL", ""))?
  let result = case Pg.connect(Env.get("BIND_TEST_LOADER_URL", "")) do
    Ok(loader) ->
      let response = exercise(gateway, loader)
      Pg.close(loader)
      response
    Err(error) -> Err("loader connection failed: #{error}")
  end
  Pg.close(gateway)
  result
end

test("unsigned rec_seq keeps the original uint64 bit layout") do
  assert_eq(rec_seq(1, 0), Ok("16777216"))
  assert_eq(rec_seq(549755813888, 1), Ok("9223372036854775809"))
  assert_eq(rec_seq(1099511627775, 16777215), Ok("18446744073709551615"))
  assert(Result.is_err(rec_seq(1099511627776, 0)))
  assert(Result.is_err(rec_seq(1, 16777216)))
end

test("Postgres load plan preserves wire identity and exact logs and events membership") do
  case run() do
    Ok(()) -> ()
    Err(error) ->
      println(error)
      assert(false)
  end
end
