import Grouping

fn start_gate() -> Grouping.Gate do
  case Grouping.start() do
    Ok(gate) -> gate
    Err(error) -> panic(error)
  end
end

fn ack(result :: Grouping.Ack!String) -> Grouping.Ack do
  case result do
    Ok(value) -> value
    Err(error) -> panic(error)
  end
end

test("a sparse group waits for the 500 ms deadline") do
  let gate = start_gate()
  let receipt = ack(Grouping.hold(gate, 0, 87_045))
  assert_eq(receipt.reason, "timer")
  assert_eq(receipt.group_count, 1)
  assert_eq(receipt.group_bytes, 87_045)
  assert(receipt.open_ns >= 500_000_000)
end

test("8 MB releases all members of one shard") do
  let gate = start_gate()
  let requests = for i in 0..92 do
    i
  end
  let receipts = Job.map(requests, fn(_) -> Grouping.hold(gate, 0, 87_045) end)
  assert_eq(List.length(receipts), 92)
  for result in receipts do
    case result do
      Ok(value) ->
        let receipt = ack(value)
        assert_eq(receipt.reason, "bytes")
        assert_eq(receipt.group_id, 1)
        assert_eq(receipt.group_count, 92)
        assert_eq(receipt.group_bytes, 92 * 87_045)
        assert_eq(receipt.node_held, 92)
      Err(error) -> panic(error)
    end
  end
end

test("350 held requests release all eight shards") do
  let gate = start_gate()
  let requests = for i in 0..350 do
    i
  end
  let receipts = Job.map(requests, fn(i) -> Grouping.hold(gate, i % 8, 87_045) end)
  assert_eq(List.length(receipts), 350)
  for result in receipts do
    case result do
      Ok(value) ->
        let receipt = ack(value)
        assert_eq(receipt.reason, "held")
        assert_eq(receipt.node_held, 350)
        assert(receipt.group_count == 43 || receipt.group_count == 44)
        assert_eq(receipt.group_bytes, receipt.group_count * 87_045)
      Err(error) -> panic(error)
    end
  end
end
