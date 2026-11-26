from Ingest import DurableReceipt, DurableSink, IngestBatch
from ObjectStore import ObjectStore
from Record import RawRecord, encode_record
from SdkRetryCache import (
  SdkRetryCache,
  empty_retry_cache,
  recently_confirmed,
  remember_confirmation
)
from Segment import SegmentBatch, encode_segment, stream_prefix
from SigV4 import signing_key
from StreamFence import AppendOutcome, append_next

pub type RegisterStream = Fun(Int, String, String) -> Int!String

fn pending_limit() -> Int = 350

fn segment_limit() -> Int = 8_000_000

fn buffered_bytes_limit() -> Int = 32_000_000

fn batch_age_ns() -> Int = 500_000_000

fn heartbeat_ns() -> Int = 30_000_000_000

type ReceiptState do
  Waiting
  Delivered
  WaiterGone
end

struct Permit do
  slot :: Int
  flush_epoch :: Int
  receipt :: Channel<Bool>
end

type Admission do
  Cached
  Write(Permit)
  Join(Permit)
end

struct Reservation do
  permit :: Permit
  bytes :: Int
  state :: ReceiptState
  retry_key :: Option<String>
end

struct Budget do
  receipts :: List<Channel<Bool>>
  free :: List<Int>
  pending :: Map<Int, Reservation>
  bytes :: Int
  flush_epoch :: Int
  workers :: Int
  closing :: Bool
  failed_close :: Bool
  retry_clock :: Fun() -> Int
  retry_cache :: SdkRetryCache
  # A key exists while its leader owns the write. The list holds follower slots.
  retry_waiters :: Map<String, List<Int>>
end

fn free_permit(budget :: Budget, reservation :: Reservation) -> Budget do
  let slot = reservation.permit.slot
  %{budget |
    free: List.append(budget.free, slot),
    pending: Map.delete(budget.pending, slot),
    bytes: budget.bytes - reservation.bytes
  }
end

fn post_receipt(receipt :: Channel<Bool>, stored :: Bool) do
  case Channel.try_send(receipt, stored) do
    Err("channel busy") ->
      Timer.sleep(1)
      post_receipt(receipt, stored)
    _ -> ()
  end
end

fn finish_permit(budget :: Budget, slot :: Int, stored :: Bool) -> Budget do
  let reservation = Map.get(budget.pending, slot)
  case reservation.state do
    WaiterGone -> free_permit(budget, reservation)
    _ ->
      post_receipt(reservation.permit.receipt, stored)
      %{budget | pending: Map.put(budget.pending, slot, %{reservation | state: Delivered})}
  end
end

fn reserve_permit(budget :: Budget,
  bytes :: Int,
  retry_key :: Option<String>) -> (Budget, Admission) do
  let slot = List.head(budget.free)
  let free = List.tail(budget.free)
  let epoch = if List.length(free) == 0 do
    budget.flush_epoch + 1
  else
    budget.flush_epoch
  end
  let permit = Permit {
    slot: slot,
    flush_epoch: budget.flush_epoch,
    receipt: List.get(budget.receipts, slot)
  }
  let reservation = Reservation {
    permit: permit,
    bytes: bytes,
    state: Waiting,
    retry_key: retry_key
  }
  let budget = %{budget |
    free: free,
    pending: Map.put(budget.pending, slot, reservation),
    bytes: budget.bytes + bytes,
    flush_epoch: epoch
  }
  case retry_key do
    None -> (budget, Write(permit))
    Some(key) ->
      if Map.has_key(budget.retry_waiters, key) do
        let waiters = Map.get(budget.retry_waiters, key)
        let retry_waiters = Map.put(budget.retry_waiters, key, List.append(waiters, slot))
        (%{budget | retry_waiters: retry_waiters}, Join(permit))
      else
        (%{budget | retry_waiters: Map.put(budget.retry_waiters, key, [])}, Write(permit))
      end
  end
end

fn finish_write(budget :: Budget, slot :: Int, stored :: Bool) -> Budget do
  let retry_key = Map.get(budget.pending, slot).retry_key
  let budget = finish_permit(budget, slot, stored)
  case retry_key do
    None -> budget
    Some(key) ->
      let waiters = Map.get(budget.retry_waiters, key)
      let budget = List.reduce(waiters,
        budget,
        fn current, waiter -> finish_permit(current, waiter, stored) end)
      let cache = if stored do
        remember_confirmation(budget.retry_cache, key, budget.retry_clock())
      else
        budget.retry_cache
      end
      %{budget | retry_cache: cache, retry_waiters: Map.delete(budget.retry_waiters, key)}
  end
end

fn detach_permit(budget :: Budget, slot :: Int) -> Budget do
  let reservation = Map.get(budget.pending, slot)
  case reservation.state do
    Delivered ->
      # If the wait timed out as the result arrived, clear it before slot reuse.
      let _ = Channel.recv(reservation.permit.receipt, 0)
      free_permit(budget, reservation)
    _ -> %{budget | pending: Map.put(budget.pending, slot, %{reservation | state: WaiterGone})}
  end
end

service PendingBudget do
  fn init(workers :: Int, receipts :: List<Channel<Bool>>, retry_clock :: Fun() -> Int) -> Budget do
    let free = for slot in 0..pending_limit() do
      slot
    end
    Budget {
      receipts: receipts,
      free: free,
      pending: Map.new(),
      bytes: 0,
      flush_epoch: 0,
      workers: workers,
      closing: false,
      failed_close: false,
      retry_clock: retry_clock,
      retry_cache: empty_retry_cache(),
      retry_waiters: Map.new()
    }
  end

  call Reserve(bytes :: Int, retry_key :: Option<String>) :: Admission!String do |state|
    if state.closing || Process.shutdown_requested() || List.length(state.free) == 0 do
      (state, Err("gateway batch writer is full or closing"))
    else if state.bytes + bytes > buffered_bytes_limit() do
      (%{state | flush_epoch: state.flush_epoch + 1}, Err("gateway batch byte budget is full"))
    else
      let cached = case retry_key do
        Some(key) -> recently_confirmed(state.retry_cache, key, state.retry_clock())
        None -> false
      end
      if cached do
        (state, Ok(Cached))
      else
        let (next, admission) = reserve_permit(state, bytes, retry_key)
        (next, Ok(admission))
      end
    end
  end

  call Refuse(slot :: Int) :: Unit do |state|
    (detach_permit(finish_write(state, slot, false), slot), ())
  end

  call Finish(slots :: List<Int>, stored :: Bool) :: Unit do |state|
    (List.reduce(slots, state, fn budget, slot -> finish_write(budget, slot, stored) end), ())
  end

  call Detach(slot :: Int) :: Unit do |state|
    (detach_permit(state, slot), ())
  end

  call Status() :: (Bool, Int) do |state|
    (state, (state.closing && Map.size(state.pending) == 0, state.flush_epoch))
  end

  call Stop() :: Unit do |state|
    (%{state | closing: true, flush_epoch: state.flush_epoch + 1}, ())
  end

  call WorkerDone(closed :: Bool) :: Unit do |state|
    (%{state | workers: state.workers - 1, failed_close: state.failed_close || !closed}, ())
  end

  call ShutdownStatus() :: (Int, Bool) do |state|
    (state, (state.workers, state.failed_close))
  end
end

struct PendingBatch do
  batch :: SegmentBatch
  bytes :: Int
  queued_at :: Int
  flush_epoch :: Int
  permit_slot :: Int
end

pub struct GroupedSink do
  budget :: Pid
  queues :: List<Channel<PendingBatch>>
end

## A stable shard mapping for integer project IDs.
pub fn shard_for_project(project_id :: Int, shard_count :: Int) -> Int = project_id % shard_count

pub fn start_grouped_sink(store :: ObjectStore,
  secret :: String,
  gateway_id :: String,
  shard_count :: Int,
  registrar :: RegisterStream) -> GroupedSink!String do
  start_grouped_sink_with_clock(store,
    secret,
    gateway_id,
    shard_count,
    registrar,
    fn -> Monotonic.now_nanos() end)
end

pub fn start_grouped_sink_with_clock(store :: ObjectStore,
  secret :: String,
  gateway_id :: String,
  shard_count :: Int,
  registrar :: RegisterStream,
  retry_clock :: Fun() -> Int) -> GroupedSink!String do
  if shard_count < 1 || shard_count > 256 do
    return Err("shard count must be between 1 and 256")
  end
  if !Regex.is_match(~r/\A[A-Za-z0-9_-]{1,64}\z/, gateway_id) || secret == "" do
    return Err("invalid gateway writer configuration")
  end
  let queues = for _shard in 0..shard_count do
    Channel.bounded(pending_limit(), :reject_newest)?
  end
  let receipts = for _slot in 0..pending_limit() do
    Channel.bounded(1, :reject_newest)?
  end
  let budget = PendingBudget.start(shard_count, receipts, retry_clock)
  for shard in 0..shard_count do
    let _ = spawn(write_shard,
      store,
      secret,
      gateway_id,
      shard,
      registrar,
      budget,
      List.get(queues, shard))
  end
  Ok(GroupedSink { budget: budget, queues: queues })
end

## Call after the HTTP server drains its accepted connections.
pub fn stop_grouped_sink(sink :: GroupedSink) -> Unit!String do
  PendingBudget.stop(sink.budget)
  wait_for_writers(sink.budget, Monotonic.now_nanos() + 125_000_000_000)
end

fn wait_for_writers(budget :: Pid, deadline :: Int) -> Unit!String do
  let (remaining, failed) = PendingBudget.shutdown_status(budget)
  if remaining == 0 do
    if failed do
      Err("gateway stream close failed")
    else
      Ok(())
    end
  else if Monotonic.now_nanos() >= deadline do
    Err("gateway stream close timed out")
  else
    Timer.sleep(10)
    wait_for_writers(budget, deadline)
  end
end

## The record encoding matches the segment encoder. Reserve 512 bytes per
## batch for its trailer boundary, project counters, and shared trailer fields.
fn batch_bytes(records :: List<RawRecord>, bytes :: Int) -> Int!String do
  case records do
    [] -> Ok(bytes)
    record :: rest ->
      let next = bytes + Bytes.length(Bytes.from_utf8(encode_record(record)?)) + 1
      if next > segment_limit() do
        Err("batch exceeds the segment byte limit")
      else
        batch_bytes(rest, next)
      end
  end
end

impl DurableSink for GroupedSink do
  fn persist_batch(self, batch :: IngestBatch) -> DurableReceipt!String do
    persist(self, batch, None)
  end
end

pub struct SdkRetrySink do
  grouped :: GroupedSink
end

pub fn sdk_retry_sink(grouped :: GroupedSink) -> SdkRetrySink do
  SdkRetrySink { grouped: grouped }
end

impl DurableSink for SdkRetrySink do
  fn persist_batch(self, batch :: IngestBatch) -> DurableReceipt!String do
    let batch = %{batch | batch_id: String.to_lower(batch.batch_id)}
    persist(self.grouped, batch, Some("#{batch.key.project_id}/#{batch.batch_id}"))
  end
end

fn persist(sink :: GroupedSink,
  batch :: IngestBatch,
  retry_key :: Option<String>) -> DurableReceipt!String do
  if batch.key.project_id < 1
    || batch.key.project_id > 4_294_967_295
    || !Regex.is_match(~r/\A[0-9A-Fa-f-]{36}\z/, batch.batch_id) do
    return Err("invalid durable batch identity")
  end
  let bytes = batch_bytes(batch.records, 512)?
  case PendingBudget.reserve(sink.budget, bytes, retry_key)? do
    Cached -> Ok(Committed)
    Join(permit) -> wait_for_receipt(sink.budget, permit)
    Write(permit) ->
      let shard = shard_for_project(batch.key.project_id, List.length(sink.queues))
      let request = PendingBatch {
        batch: SegmentBatch {
          project_id: batch.key.project_id,
          batch_id: batch.batch_id,
          records: batch.records
        },
        bytes: bytes,
        queued_at: Monotonic.now_nanos(),
        flush_epoch: permit.flush_epoch,
        permit_slot: permit.slot
      }
      case Channel.try_send(List.get(sink.queues, shard), request) do
        Ok(_) -> wait_for_receipt(sink.budget, permit)
        Err(_) ->
          PendingBudget.refuse(sink.budget, permit.slot)
          Err("gateway shard queue refused the batch")
      end
  end
end

fn wait_for_receipt(budget :: Pid, permit :: Permit) -> DurableReceipt!String do
  let reply = Channel.recv(permit.receipt, 250_000_000_000)
  PendingBudget.detach(budget, permit.slot)
  case reply do
    Ok(true) -> Ok(Committed)
    _ -> Err("durable segment could not be confirmed")
  end
end

struct Group do
  batches :: List<PendingBatch>
  bytes :: Int
end

fn collect_group(group :: Group,
  first :: PendingBatch,
  queue :: Channel<PendingBatch>,
  budget :: Pid) -> (Group, Option<PendingBatch>) do
  let (closing, epoch) = PendingBudget.status(budget)
  let remaining = first.queued_at + batch_age_ns() - Monotonic.now_nanos()
  if group.bytes >= segment_limit() do
    return (group, None)
  end
  let wait = if remaining <= 0
    || closing
    || Process.shutdown_requested()
    || epoch != first.flush_epoch do
    0
  else if remaining < 10_000_000 do
    remaining
  else
    10_000_000
  end
  case Channel.recv(queue, wait) do
    Ok(next) ->
      if group.bytes + next.bytes > segment_limit() do
        (group, Some(next))
      else
        let group = Group {
          batches: List.append(group.batches, next),
          bytes: group.bytes + next.bytes
        }
        collect_group(group, first, queue, budget)
      end
    _ ->
      if wait == 0 do
        (group, None)
      else
        collect_group(group, first, queue, budget)
      end
  end
end

struct Writer do
  store :: ObjectStore
  gateway_id :: String
  shard :: Int
  register :: RegisterStream
  budget :: Pid
  queue :: Channel<PendingBatch>
end

struct Stream do
  boot_id :: String
  prefix :: String
  confirmed :: Int
  flush_floor :: Option<Int>
  last_activity :: Int
end

fn fresh_stream(writer :: Writer) -> Stream!String do
  let nonce = case Crypto.random_bytes(16) do
    Ok(bytes) -> Bytes.to_hex(bytes)
    Err(_) -> return Err("could not generate stream identity")
  end
  let boot_id = "#{DateTime.to_unix_ms(DateTime.utc_now())}-#{nonce}"
  let prefix = stream_prefix(writer.shard, writer.gateway_id, boot_id)?
  Ok(Stream {
    boot_id: boot_id,
    prefix: prefix,
    confirmed: 0,
    flush_floor: None,
    last_activity: Monotonic.now_nanos()
  })
end

fn register_if_needed(writer :: Writer, stream :: Stream) -> Stream!String do
  case stream.flush_floor do
    Some(_) -> Ok(stream)
    None ->
      let floor = writer.register(writer.shard, writer.gateway_id, stream.boot_id)?
      if floor < 0 do
        return Err("negative stream registration floor")
      end
      Ok(%{stream | flush_floor: Some(floor)})
  end
end

fn try_register(writer :: Writer, stream :: Stream) -> Stream do
  case register_if_needed(writer, stream) do
    Ok(registered) -> registered
    Err(_) -> stream
  end
end

fn confirm(writer :: Writer,
  key :: borrow SecretBytes,
  stream :: Stream,
  write_id :: String,
  body :: Bytes) -> Int!String do
  let outcome = case append_next(writer.store,
    key,
    stream.prefix,
    stream.confirmed,
    write_id,
    body) do
    Ok(outcome) -> outcome
    Err(_) -> append_next(writer.store, key, stream.prefix, stream.confirmed, write_id, body)?
  end
  case outcome do
    Appended(index) | Reconciled(index) -> Ok(index)
    SlotOccupied -> Err("stream slot occupied by another write")
  end
end

fn flush(writer :: Writer,
  key :: borrow SecretBytes,
  stream :: Stream,
  batches :: List<SegmentBatch>,
  closed :: Bool) -> Stream!String do
  let floor = case stream.flush_floor do
    Some(floor) -> floor
    None -> return Err("stream registration required")
  end
  let now = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  let flushed_ns = if now > floor do
    now
  else
    floor
  end
  let body = encode_segment(flushed_ns, closed, batches, [])?
  let write_id = "#{stream.boot_id}-#{stream.confirmed + 1}"
  let confirmed = confirm(writer, key, stream, write_id, body)?
  Ok(%{stream |
    confirmed: confirmed,
    flush_floor: Some(flushed_ns),
    last_activity: Monotonic.now_nanos()
  })
end

fn write_group(writer :: Writer,
  key :: borrow SecretBytes,
  stream :: Stream,
  group :: Group) -> Stream!String do
  let accepted = group.batches
  let batches = List.map(accepted, fn pending -> pending.batch end)
  let (next, receipt) = case register_if_needed(writer, stream) do
    Err(_) ->
      (Ok(%{stream | last_activity: Monotonic.now_nanos()}), false)
    Ok(registered) ->
      case flush(writer, key, registered, batches, false) do
        Ok(confirmed) -> (Ok(confirmed), true)
        # The loader owns the settled cursor and fences the abandoned prefix.
        Err(_) -> (fresh_stream(writer), false)
      end
  end
  PendingBudget.finish(writer.budget,
    List.map(accepted, fn request -> request.permit_slot end),
    receipt)
  let next = next?
  if next.boot_id != stream.boot_id && !Process.shutdown_requested() do
    Ok(try_register(writer, next))
  else
    Ok(next)
  end
end

fn idle_stream(writer :: Writer, key :: borrow SecretBytes, stream :: Stream) -> Stream!String do
  if Monotonic.now_nanos() - stream.last_activity < heartbeat_ns() do
    return Ok(stream)
  end
  case register_if_needed(writer, stream) do
    Err(_) -> Ok(%{stream | last_activity: Monotonic.now_nanos()})
    Ok(registered) ->
      case flush(writer, key, registered, [], false) do
        Ok(confirmed)
        Err(_) ->
          let next = fresh_stream(writer)?
          Ok(try_register(writer, next))
      end
  end
end

fn close_stream(writer :: Writer, key :: borrow SecretBytes, stream :: Stream) -> Unit!String do
  case stream.flush_floor do
    None -> Ok(())
    Some(_) ->
      let _ = flush(writer, key, stream, [], true)?
      Ok(())
  end
end

fn write_loop(writer :: Writer,
  key :: borrow SecretBytes,
  stream :: Stream,
  carry :: Option<PendingBatch>) -> Unit!String do
  let (closing, _) = PendingBudget.status(writer.budget)
  let pending = case carry do
    Some(_) -> carry
    None ->
      let wait = if closing do
        0
      else
        50_000_000
      end
      case Channel.recv(writer.queue, wait) do
        Ok(batch) -> Some(batch)
        Err("channel empty") -> None
        Err(error) -> return Err(error)
      end
  end
  case pending do
    Some(first) ->
      let initial = Group { batches: [first], bytes: first.bytes }
      let (group, carry) = collect_group(initial, first, writer.queue, writer.budget)
      let next = write_group(writer, key, stream, group)?
      write_loop(writer, key, next, carry)
    None ->
      if closing do
        close_stream(writer, key, stream)
      else
        let next = if Process.shutdown_requested() do
          Ok(stream)
        else
          idle_stream(writer, key, stream)
        end
        write_loop(writer, key, next?, None)
      end
  end
end

actor write_shard(store :: ObjectStore,
  secret :: String,
  gateway_id :: String,
  shard :: Int,
  registrar :: RegisterStream,
  budget :: Pid,
  queue :: Channel<PendingBatch>) do
  let writer = Writer {
    store: store,
    gateway_id: gateway_id,
    shard: shard,
    register: registrar,
    budget: budget,
    queue: queue
  }
  let result = case signing_key(secret) do
    Err(_) -> Err("could not load object store signing key")
    Ok(key) ->
      let result = case fresh_stream(writer) do
        Ok(stream) -> write_loop(writer, key, try_register(writer, stream), None)
        Err(error)
      end
      Secret.destroy(key)
      result
  end
  case result do
    Ok(_) -> PendingBudget.worker_done(budget, true)
    Err(error) ->
      io_eprintln("gateway shard #{shard}: #{error}")
      PendingBudget.worker_done(budget, false)
  end
end
