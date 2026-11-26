from LoadMeta import (
  StreamKey,
  RetirementProof,
  register_stream,
  acquire_lease,
  renew_lease,
  open_streams,
  claim_segment,
  pending_segments,
  mark_segment_loaded,
  retire_stream,
  shard_watermark
)

fn two_streams(gateway :: borrow PgConn, loader :: borrow PgConn) -> Unit!String do
  let shard = 20
  let slow = StreamKey { shard_id: shard, gateway_id: "slow", boot_id: "boot" }
  let fast = StreamKey { shard_id: shard, gateway_id: "fast", boot_id: "boot" }
  let slow_bound = register_stream(gateway, slow)?
  let fast_bound = register_stream(gateway, fast)?
  assert_eq(register_stream(gateway, slow)?, slow_bound)
  assert(fast_bound >= slow_bound)
  assert_eq(shard_watermark(loader, shard)?, slow_bound)
  let lease = case acquire_lease(loader, shard, "first", 30000)? do
    Some(lease) -> lease
    None -> return Err("first loader could not acquire the lease")
  end
  assert_eq(acquire_lease(loader, shard, "standby", 30000)?, None)
  renew_lease(loader, lease, 30000)?
  let streams = open_streams(loader, shard)?
  assert_eq(List.length(streams), 2)
  let fast_stream = List.head(streams)
  assert_eq(fast_stream.gateway_id, "fast")
  assert_eq(fast_stream.flush_floor_ns, fast_bound)
  assert_eq(fast_stream.claimed_through, 0)
  assert_eq(fast_stream.loaded_through, 0)
  assert_eq(fast_stream.closed_segment_no, None)
  let fast_claim = claim_segment(loader, lease, fast, 1)?
  let retry = claim_segment(loader, lease, fast, 1)?
  assert_eq(retry.ordinal, fast_claim.ordinal)
  let pending = pending_segments(loader, shard, 1)?
  assert_eq(List.length(pending), 1)
  assert_eq(List.head(pending).ordinal, fast_claim.ordinal)
  let fast_flush = fast_bound + 400
  mark_segment_loaded(loader, lease, fast_claim.ordinal, fast_flush, false)?
  assert_eq(shard_watermark(loader, shard)?, slow_bound)
  let slow_claim = claim_segment(loader, lease, slow, 1)?
  assert(slow_claim.ordinal > fast_claim.ordinal)
  mark_segment_loaded(loader, lease, slow_claim.ordinal, slow_bound, false)?
  assert_eq(shard_watermark(loader, shard)?, slow_bound)
  let closed = claim_segment(loader, lease, slow, 2)?
  mark_segment_loaded(loader, lease, closed.ordinal, slow_bound + 1, true)?
  assert_eq(shard_watermark(loader, shard)?, slow_bound + 1)
  let closing = List.head(List.reverse(open_streams(loader, shard)?))
  assert_eq(closing.closed_segment_no, Some(2))
  retire_stream(loader, lease, slow, RetirementProof.CleanClose(2))?
  retire_stream(loader, lease, slow, RetirementProof.CleanClose(2))?
  assert_eq(shard_watermark(loader, shard)?, fast_flush)
  retire_stream(loader, lease, fast, RetirementProof.TerminalListing(1, "fixture://settled/fast"))?
  assert_eq(List.length(open_streams(loader, shard)?), 0)
  assert_eq(List.length(pending_segments(loader, shard, 10)?), 0)
  assert_eq(shard_watermark(loader, shard)?, fast_flush)
  Ok(())
end

fn run() -> Unit!String do
  let gateway = Pg.connect(Env.get("BIND_TEST_GATEWAY_URL", ""))?
  let result = case Pg.connect(Env.get("BIND_TEST_LOADER_URL", "")) do
    Ok(loader) ->
      let loaded = two_streams(gateway, loader)
      Pg.close(loader)
      loaded
    Err(error) -> Err("loader connection failed: #{error}")
  end
  Pg.close(gateway)
  result
end

test("Postgres adapter holds the watermark for a delayed stream until both streams are settled") do
  case run() do
    Ok(()) -> ()
    Err(error) ->
      println(error)
      assert(false)
  end
end
