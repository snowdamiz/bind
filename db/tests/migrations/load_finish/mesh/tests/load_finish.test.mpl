from LoadMeta import StreamKey, acquire_lease, register_stream
from LoadFinish import finish_unit, finish_replay
from LoadPlan import WriteTarget, PartObservation, Projection, read_segment, bind_inputs, plan_unit
from LoadPlanStore import (
  pin_unit,
  select_batches,
  prepare_unit,
  unmarked_parts,
  mark_chunk,
  active_unit
)
from Record import RawRecord, decode_segment_record
from Segment import SegmentBatch, RejectCounts, encode_segment

fn fixture(project_id :: Int, ts :: Int, text :: String) -> RawRecord!String do
  decode_segment_record("{\"project_id\":#{project_id},\"ts\":#{ts},\"body\":\"#{text}\","
    <> """"env":"prod","service":"test","release":"r1","observed_ts":1,"severity":3,"attrs":{}}""")
end

fn project(_snapshot :: Int,
  _ordinal :: Int,
  index :: Int,
  _row :: RawRecord) -> Projection!String do
  case index do
    3 -> Ok(DeletedRecord)
    1 -> Ok(Projected("log", None))
    _ -> Ok(Projected("log", Some("event")))
  end
end

fn exercise(gateway :: borrow PgConn, conn :: borrow PgConn) -> Unit!String do
  let shard = 20
  let a = StreamKey { shard_id: shard, gateway_id: "a", boot_id: "boot" }
  let b = StreamKey { shard_id: shard, gateway_id: "b", boot_id: "boot" }
  let _ = register_stream(gateway, a)?
  let day = 86400000000000
  let flush = register_stream(gateway, b)? + day
  let lease = case acquire_lease(conn, shard, "mesh", 120000)? do
    Some(lease) -> lease
    None -> return Err("could not acquire the test lease")
  end
  let first_records = [
    fixture(1, flush, String.repeat("a", 317))?,
    fixture(1, flush, String.repeat("b", 500))?,
    fixture(1, flush - 31 * day, "old")?,
    fixture(1, flush, "deleted")?
  ]
  let rejects = RejectCounts { unknown_key: 0, rate_limit: 0, quota: 2, oversize: 0 }
  let first_wire = encode_segment(flush,
    false,
    [SegmentBatch { project_id: 1, batch_id: "primary", records: first_records }],
    [(Some(1), rejects)])?
  let second_wire = encode_segment(flush,
    true,
    [
      SegmentBatch {
        project_id: 1,
        batch_id: "primary",
        records: [fixture(1, flush, "duplicate")?]
      },
      SegmentBatch { project_id: 2, batch_id: "secondary", records: [fixture(2, flush, "other")?] }
    ],
    [])?
  let first = case read_segment(a, 1, first_wire) do
    Ok(segment) -> segment
    _ -> return Err("first segment failed to decode")
  end
  let second = case read_segment(b, 1, second_wire) do
    Ok(segment) -> segment
    _ -> return Err("second segment failed to decode")
  end
  let retention = Map.put(Map.put(Map.new(), 1, 30), 2, 30)
  let pin = pin_unit(conn, lease, 7, retention, [first, second])?
  let target = WriteTarget { first_ordinal: pin.first_ordinal, incarnation: "live" }
  let inputs = bind_inputs(pin, [first, second])?
  let selected = select_batches(conn, lease, inputs)?
  let plan = plan_unit(selected, project)?
  prepare_unit(conn, lease, target, plan)?
  let parts = unmarked_parts(conn, shard, target)?
  assert_eq(List.length(parts), 2)
  for part in parts do
    let observed = PartObservation {
      partition_day: part.key.partition_day,
      rec_seqs: List.map(part.rows, fn row -> row.rec_seq end)
    }
    mark_chunk(conn, lease, target, part.key.chunk, part.key.table_name, [observed])?
  end
  assert(Result.is_err(finish_replay(conn, lease, target)))
  let finished = finish_unit(conn,
    lease,
    target,
    inputs,
    fn ordinal, index, _row -> Ok(ordinal == pin.first_ordinal && index == 1) end)?
  assert_eq(finished.log_rows, 3)
  assert_eq(finished.event_rows, 1)
  assert_eq(finish_replay(conn, lease, target)?.log_rows, 3)
  case active_unit(conn, shard)? do
    None -> assert(true)
    Some(_) -> assert(false)
  end
  Ok(())
end

fn run() -> Unit!String do
  let gateway = Pg.connect(Env.get("BIND_TEST_GATEWAY_URL", ""))?
  let response = case Pg.connect(Env.get("BIND_TEST_LOADER_URL", "")) do
    Ok(conn) ->
      let outcome = exercise(gateway, conn)
      Pg.close(conn)
      outcome
    Err(error) -> Err(error)
  end
  Pg.close(gateway)
  response
end

test("finish bills retained source records and retries with only the target") do
  case run() do
    Ok(_) -> assert(true)
    Err(error) ->
      println(error)
      assert(false)
  end
end
