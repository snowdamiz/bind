from Listing import ListPage
from ObjectStore import ObjectStore, close_store, get_object, list_objects, open_store, put_object
from SigV4 import signing_key

fn ordinal(index :: Int) -> String do
  let padded = "000000#{index}"
  let length = String.length(padded)
  String.slice(padded, length - 6, length)
end

fn object_key(prefix :: String, index :: Int) -> String do
  "#{prefix}#{ordinal(index)}.bin"
end

fn read_payload(path :: String, offset :: Int, size :: Int) -> Result<Bytes, String> do
  # Mesh reads binary file ranges in chunks of at most 64 KiB.
  if size > 65536 do
    let left_size = size / 2
    let left = read_payload(path, offset, left_size)?
    let right = read_payload(path, offset + left_size, size - left_size)?
    return Bytes.concat(left, right)
  end
  case File.read_bytes(path, offset, size) do
    Ok(body) ->
      if Bytes.length(body) == size do
        Ok(body)
      else
        Err("synthetic payload fixture has the wrong size")
      end
    Err(_) -> Err("synthetic payload fixture could not be read")
  end
end

fn check_visible(store :: ObjectStore,
  key :: borrow SecretBytes,
  prefix :: String,
  index :: Int) -> Result<Int, String> do
  let previous = object_key(prefix, index - 1)
  let started = Monotonic.now_nanos()
  let page :: ListPage = list_objects(store, key, prefix, Some(previous), 1)?
  let elapsed = Monotonic.now_nanos() - started
  if page.keys == [object_key(prefix, index)] do
    Ok(elapsed)
  else
    Err("LIST did not return the just-acknowledged key first")
  end
end

fn transfer(store :: ObjectStore,
  key :: borrow SecretBytes,
  prefix :: String,
  operation :: String,
  index :: Int,
  fixture :: Bytes) -> Result<Int, String> do
  let path = object_key(prefix, index)
  let body = Bytes.concat(Bytes.from_utf8(ordinal(index)), fixture)?
  let started = Monotonic.now_nanos()
  if operation == "PUT" do
    put_object(store, key, path, body)?
    Ok(Monotonic.now_nanos() - started)
  else
    let actual = get_object(store, key, path, Bytes.length(body))?
    let elapsed = Monotonic.now_nanos() - started
    if !Bytes.secure_equals(actual, body) do
      return Err("GET content mismatch")
    end
    Ok(elapsed)
  end
end

fn command(store :: ObjectStore,
  key :: borrow SecretBytes,
  prefix :: String,
  fixture :: Bytes,
  command_line :: String) -> Result<Int, String> do
  case String.split(command_line, " ") do
    [operation, ordinal_text] ->
      case String.to_int(ordinal_text) do
        Some(index) ->
          if index < 1 || index > 1000 do
            return Err("invalid gate ordinal")
          end
          case operation do
            "LIST" -> check_visible(store, key, prefix, index)
            "PUT" | "GET" -> transfer(store, key, prefix, operation, index, fixture)
            _ -> Err("invalid gate operation")
          end
        None -> Err("invalid gate ordinal")
      end
    _ -> Err("invalid gate command")
  end
end

fn serve(store :: ObjectStore, key :: borrow SecretBytes, prefix :: String, fixture :: Bytes) do
  case IO.read_line() do
    Ok(line) ->
      case command(store, key, prefix, fixture, line) do
        Ok(nanos) -> println("OK #{nanos}")
        Err(reason) -> println("ERROR #{reason}")
      end
      serve(store, key, prefix, fixture)
    Err(_) -> ()
  end
end

fn run() -> Result<(), String> do
  let secret = Env.get("BIND_OBJECTSTORE_SECRET", "")
  let prefix = Env.get("BIND_OBJECTSTORE_PREFIX", "")
  if secret == "" || prefix == "" do
    return Err("gate configuration is incomplete")
  end
  let key = case signing_key(secret) do
    Ok(key) -> key
    Err(_) -> return Err("could not initialize the signing key")
  end
  let fixture_path = Env.get("BIND_OBJECTSTORE_FIXTURE", "")
  let fixture = if fixture_path == "" do
    Bytes.empty()
  else
    read_payload(fixture_path, 0, Env.get_int("BIND_OBJECTSTORE_FIXTURE_SIZE", 0))?
  end
  let store = open_store(Env.get("BIND_OBJECTSTORE_HOST", ""),
    Env.get("BIND_OBJECTSTORE_BUCKET", ""),
    Env.get("BIND_OBJECTSTORE_REGION", ""),
    Env.get("BIND_OBJECTSTORE_ACCESS_KEY", ""),
    Env.get("BIND_OBJECTSTORE_TLS", "") == "1")?
  println("READY")
  serve(store, key, prefix, fixture)
  close_store(store)
  Secret.destroy(key)
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(reason) -> println("ERROR #{reason}")
  end
end
