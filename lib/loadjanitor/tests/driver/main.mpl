from LoadFinish import finish_replay, finish_unit
from LoadJanitor import JanitorResult, eligible_ordinals, retire_segment
from LoadMeta import LoaderLease, SegmentClaim, StreamKey
from LoadPlan import Projection, WriteTarget, bind_inputs, plan_unit, read_segment
from LoadPlanStore import active_unit, pin_unit, prepare_unit, select_batches
from LoadQuarantine import QuarantineInspection, inspect_claim, record_insert_rejection
from JanitorSlot import read_source
from ObjectStore import ObjectStore, close_store, open_store
from Record import RawRecord
from Segment import stream_prefix
from SigV4 import signing_key
from StreamFence import AppendOutcome, append_next

fn number(value :: String) -> Int!String do
  case String.to_int(value) do
    Some(n) -> Ok(n)
    None -> Err("invalid test number")
  end
end

fn project(_snapshot :: Int,
  _ordinal :: Int,
  index :: Int,
  _row :: RawRecord) -> Projection!String do
  Ok(Projection.Projected("row-#{index}", None))
end

fn load(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  claim :: SegmentClaim,
  operation :: String) -> String!String do
  let source = read_source(store, secret, claim)?
  let stream = StreamKey {
    shard_id: claim.shard_id,
    gateway_id: claim.gateway_id,
    boot_id: claim.boot_id
  }
  let segment = case read_segment(stream, claim.segment_no, source.response.body_bytes) do
    Ok(value) -> value
    Err(_) -> return Err("test input did not decode")
  end
  let incarnation = Env.get("BIND_JANITOR_TARGET", "")
  if operation == "prepare" do
    let pin = pin_unit(conn, lease, 1, Map.put(Map.new(), 1, 30), [segment])?
    let inputs = bind_inputs(pin, [segment])?
    let selected = select_batches(conn, lease, inputs)?
    let plan = plan_unit(selected, project)?
    let target = WriteTarget { first_ordinal: pin.first_ordinal, incarnation: incarnation }
    prepare_unit(conn, lease, target, plan)?
    return Ok("PREPARED #{List.length(plan.rows)} #{plan.bad_rows}")
  end
  let pin = case active_unit(conn, claim.shard_id)? do
    Some(pin) -> pin
    None -> return Err("no active test load unit")
  end
  let target = WriteTarget { first_ordinal: pin.first_ordinal, incarnation: incarnation }
  let finished = finish_unit(conn,
    lease,
    target,
    bind_inputs(pin, [segment])?,
    fn _ordinal, _index, _row -> Ok(false) end)?
  let retried = finish_replay(conn, lease, target)?
  Ok("FINISHED #{finished.log_rows} #{retried.log_rows}")
end

fn command(store :: ObjectStore,
  secret :: borrow SecretBytes,
  operation :: String,
  shard :: Int,
  ordinal :: Int,
  gateway_id :: String,
  segment_no :: Int,
  args :: List<String>) -> String!String do
  let url = Env.get("BIND_JANITOR_DB", "")
  let lease = LoaderLease {
    shard_id: shard,
    holder: Env.get("BIND_JANITOR_HOLDER", "owner"),
    epoch: number(Env.get("BIND_JANITOR_EPOCH", "1"))?
  }
  let claim = SegmentClaim {
    shard_id: shard,
    gateway_id: gateway_id,
    boot_id: "boot",
    segment_no: segment_no,
    ordinal: ordinal
  }
  case (operation, args) do
    ("append", [path, size]) ->
      let bytes = File.read_bytes(path, 0, number(size)?)?
      let prefix = stream_prefix(shard, gateway_id, "boot")?
      case append_next(store, secret, prefix, segment_no - 1, "fixture-append", bytes)? do
        AppendOutcome.Appended(_) -> Ok("APPENDED")
        AppendOutcome.Reconciled(_) -> Ok("RECONCILED")
        AppendOutcome.SlotOccupied -> Ok("OCCUPIED")
      end
    ("retire", []) ->
      case retire_segment(url, store, secret, lease, ordinal)? do
        JanitorResult.Retired -> Ok("RETIRED")
        JanitorResult.Retained -> Ok("RETAINED")
      end
    ("inspect", []) ->
      case inspect_claim(url, store, secret, lease, claim)? do
        QuarantineInspection.ReadableSegment(decoded, bad) -> Ok("READABLE #{decoded.rows} #{bad}")
        QuarantineInspection.WholeObjectQuarantined -> Ok("WHOLE")
      end
    ("insert-rejection", [index, evidence]) ->
      record_insert_rejection(url, store, secret, lease, claim, number(index)?, evidence)?
      Ok("RECEIPT")
    ("eligible", []) ->
      let conn = Pg.connect(url)?
      let outcome = eligible_ordinals(conn, store, lease, 0, 256)
      Pg.close(conn)
      let ordinals = outcome?
      Ok(String.join(List.map(ordinals, String.from), ","))
    ("prepare", []) | ("finish", []) ->
      let conn = Pg.connect(url)?
      let outcome = load(conn, store, secret, lease, claim, operation)
      Pg.close(conn)
      outcome
    _ -> Err("unknown test command")
  end
end

fn run() -> String!String do
  case Env.args() do
    _ :: operation :: shard :: ordinal :: gateway_id :: segment_no :: args ->
      let store = open_store(Env.get("BIND_JANITOR_HOST", ""),
        "bind-stream-fence",
        "us-east-1",
        Env.get("BIND_JANITOR_KEY", ""),
        false)?
      let secret = case signing_key(Env.get("BIND_JANITOR_SECRET", "")) do
        Ok(value) -> value
        Err(_) -> return Err("missing fixture signing key")
      end
      let outcome = command(store,
        secret,
        operation,
        number(shard)?,
        number(ordinal)?,
        gateway_id,
        number(segment_no)?,
        args)
      Secret.destroy(secret)
      close_store(store)
      outcome
    _ -> Err("expected operation, shard, ordinal, gateway, and slot")
  end
end

fn main() do
  case run() do
    Ok(result) -> println(result)
    Err(reason) ->
      println("ERROR #{reason}")
      Process.exit(1)
  end
end
