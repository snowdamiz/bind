from Listing import ListPage
from ObjectStore import (
  ObjectStore,
  close_store,
  get_object_if_present,
  head_object_if_present,
  list_objects,
  open_store
)
from SigV4 import signing_key
from StreamFence import (
  AppendOutcome,
  CloseOutcome,
  Retirement,
  append_next,
  close_next,
  retire_settled_slot,
  slot_key
)

fn command(store :: ObjectStore,
  key :: borrow SecretBytes,
  operation :: String,
  prefix :: String,
  index :: Int,
  args :: List<String>) -> Result<String, String> do
  case (operation, args) do
    ("append", [write_id, hex]) ->
      case append_next(store, key, prefix, index, write_id, Bytes.from_hex(hex)?)? do
        AppendOutcome.Appended(next) -> Ok("APPENDED #{next}")
        AppendOutcome.Reconciled(next) -> Ok("RECONCILED #{next}")
        AppendOutcome.SlotOccupied -> Ok("OCCUPIED")
      end
    ("close", [write_id]) ->
      case close_next(store, key, prefix, index, write_id)? do
        CloseOutcome.DataBeforeClose(path) -> Ok("DATA #{path}")
        CloseOutcome.StreamClosed(path) -> Ok("CLOSED #{path}")
      end
    ("retire", []) ->
      case retire_settled_slot(store, key, prefix, index)? do
        Retirement.PayloadRetired -> Ok("RETIRED")
        Retirement.MarkerRetained -> Ok("RETAINED")
      end
    ("head", []) ->
      case head_object_if_present(store, key, slot_key(prefix, index)?)? do
        Some(_) -> Ok("PRESENT")
        None -> Ok("ABSENT")
      end
    ("get", []) ->
      case get_object_if_present(store, key, slot_key(prefix, index)?, 65536)? do
        Some(response) -> Ok("BODY #{Bytes.to_hex(response.body_bytes)}")
        None -> Ok("ABSENT")
      end
    ("list", []) ->
      let page :: ListPage = list_objects(store, key, prefix, Some(slot_key(prefix, index)?), 1)?
      let state = if page.truncated do
        "MORE"
      else
        "END"
      end
      Ok("#{state} #{String.join(page.keys, ",")}")
    _ -> Err("invalid gate command")
  end
end

fn run() -> Result<String, String> do
  case Env.args() do
    _ :: operation :: prefix :: cursor :: rest ->
      let index = case String.to_int(cursor) do
        Some(index) -> index
        None -> return Err("invalid gate cursor")
      end
      let store = open_store(Env.get("BIND_FENCE_HOST", ""),
        "bind-stream-fence",
        "us-east-1",
        Env.get("BIND_FENCE_ACCESS_KEY", ""),
        false)?
      let secret = case signing_key(Env.get("BIND_FENCE_SECRET", "")) do
        Ok(secret) -> secret
        Err(_) -> return Err("failed to initialize signing key")
      end
      let result = command(store, secret, operation, prefix, index, rest)
      Secret.destroy(secret)
      close_store(store)
      result
    _ -> Err("expected operation, stream prefix and cursor")
  end
end

fn main() do
  case run() do
    Ok(output) -> println(output)
    Err(reason) ->
      println("ERROR #{reason}")
      Process.exit(1)
  end
end
