struct Group do
  id :: Int
  opened_ns :: Int
  bytes :: Int
  count :: Int
  waiters :: List<Channel<Ack>>
end

struct Waiting do
  groups :: Map<Int, Group>
  count :: Int
end

pub struct Ack do
  group_id :: Int
  reason :: String
  group_bytes :: Int
  group_count :: Int
  node_held :: Int
  open_ns :: Int
  flush_ns :: Int
end

struct Admission do
  shard :: Int
  bytes :: Int
  reply :: Channel<Ack>
end

pub struct Gate do
  pool :: Channel<Channel<Ack>>
  coordinator :: Pid<Admission>
end

fn offer<T>(channel :: Channel<T>, value :: T, retries :: Int) -> Int!String do
  let result = Channel.try_send(channel, value)
  case result do
    Err("channel busy") when retries > 0 ->
      Timer.sleep(1)
      offer(channel, value, retries - 1)
    _ -> result
  end
end

fn fail(error :: String) do
  println("gateway grouping failed: #{error}")
  Process.request_shutdown()
end

fn flush(group :: Group, reason :: String, held :: Int, now :: Int) do
  let ack = Ack {
    group_id: group.id,
    reason: reason,
    group_bytes: group.bytes,
    group_count: group.count,
    node_held: held,
    open_ns: now - group.opened_ns,
    flush_ns: now
  }
  for waiter in group.waiters do
    case offer(waiter, ack, 5) do
      Ok(_) -> ()
      Err(error) -> fail(error)
    end
  end
end

fn append(groups :: Map<Int, Group>,
  held :: Int,
  next_id :: Int,
  shard :: Int,
  bytes :: Int,
  waiter :: Channel<Ack>,
  now :: Int) do
  let (group, next) = if Map.has_key(groups, shard) do
    (Map.get(groups, shard), next_id)
  else
    (Group { id: next_id, opened_ns: now, bytes: 0, count: 0, waiters: [] }, next_id + 1)
  end
  let enlarged = Group {
    id: group.id,
    opened_ns: group.opened_ns,
    bytes: group.bytes + bytes,
    count: group.count + 1,
    waiters: List.append(group.waiters, waiter)
  }
  let total = held + 1
  if total == 350 do
    let all = Map.put(groups, shard, enlarged)
    for open_group in Map.values(all) do
      flush(open_group, "held", total, now)
    end
    (Map.new(), 0, next)
  else if enlarged.bytes >= 8_000_000 do
    flush(enlarged, "bytes", total, now)
    (Map.delete(groups, shard), total - enlarged.count, next)
  else
    (Map.put(groups, shard, enlarged), total, next)
  end
end

fn expire_one(state :: Waiting, entry :: (Int, Group), now :: Int) -> Waiting do
  let (shard, group) = entry
  if now - group.opened_ns >= 500_000_000 do
    flush(group, "timer", state.count, now)
    Waiting { groups: Map.delete(state.groups, shard), count: state.count - group.count }
  else
    state
  end
end

fn expire_due(state :: Waiting, now :: Int) -> Waiting do
  List.reduce(Map.to_list(state.groups),
    state,
    fn(waiting, entry) -> expire_one(waiting, entry, now) end)
end

fn next_deadline_ms(groups :: Map<Int, Group>) -> Int do
  if Map.size(groups) == 0 do
    60_000
  else
    let now = Monotonic.now_nanos()
    List.reduce(Map.values(groups),
      500,
      fn(soonest, group) do
        let remaining = (group.opened_ns + 500_000_000 - now + 999_999) / 1_000_000
        if remaining < 1 do
          1
        else if remaining < soonest do
          remaining
        else
          soonest
        end
      end)
  end
end

actor coordinator(state :: Waiting, next_id :: Int) do
  let delay = next_deadline_ms(state.groups)
  receive do
    admission ->
      let now = Monotonic.now_nanos()
      let waiting = expire_due(state, now)
      let (groups, count, next) = append(waiting.groups,
        waiting.count,
        next_id,
        admission.shard,
        admission.bytes,
        admission.reply,
        now)
      coordinator(Waiting { groups: groups, count: count }, next)
    after delay -> coordinator(expire_due(state, Monotonic.now_nanos()), next_id)
  end
end

pub fn start() -> Gate!String do
  # Mesh channels are process-scoped. Reuse one reply channel per upstream slot.
  let pool = Channel.bounded(400, :reject_newest)?
  for _ in 0..400 do
    let reply = Channel.bounded(1, :reject_newest)?
    offer(pool, reply, 5)?
  end
  let pid = spawn(coordinator, Waiting { groups: Map.new(), count: 0 }, 1)
  Ok(Gate { pool: pool, coordinator: pid })
end

pub fn hold(gate :: Gate, shard :: Int, bytes :: Int) -> Ack!String do
  let reply = Channel.recv(gate.pool, 0)?
  let status = send(gate.coordinator, Admission { shard: shard, bytes: bytes, reply: reply })
  if status != 0 do
    offer(gate.pool, reply, 5)?
    Err("group admission failed")
  else
    case Channel.recv(reply, 3_000_000_000) do
      Ok(ack) ->
        offer(gate.pool, reply, 5)?
        Ok(ack)
      Err(error) ->
        # A late flush might still own this channel.
        fail(error)
        Err(error)
    end
  end
end
