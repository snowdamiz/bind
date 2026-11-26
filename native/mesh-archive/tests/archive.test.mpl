from Bindings.Archive import open, push, close

fn require_bytes(hex :: String) -> Bytes do
  case Bytes.from_hex(hex) do
    Ok(bytes) -> bytes
    Err(message) -> panic(message)
  end
end

fn require_string(result :: String!String) -> String do
  case result do
    Ok(value) -> value
    Err(message) -> panic(message)
  end
end

fn require_error(result :: String!String) -> String do
  case result do
    Ok(_) -> panic("expected an archive error")
    Err(message) -> message
  end
end

fn parent() -> Bytes do
  Bytes.from_utf8(Env.get("BIND_MESH_ARCHIVE_TEST_PARENT", ""))
end

test("ABI streams and returns a verified checkout") do
  let handle = open(parent())
  assert(handle > 0)
  assert(push(handle, require_bytes("1f8b08000000000002")))
  assert(push(handle, require_bytes("ffedd4310ec220148061664fc109eca3b676f2304d65688c40008dc7175c4cba38b589e9ff2d8fbc8581fc441b7c93e2d4dcc7d91d73522b90e2dc759f592ca7487bfa9eebdec83088d2a236f048798ce57ab54ff6157ccc7af22e65edf4459b83c27ec4daffd3baab8f4dbacd618d2fe067ffd22ffa377d4bff9ba86f4ef1000000000000000000000000ffeb0d05eeaeec00280000")))
  let root = require_string(close(handle, true))
  assert_eq(require_string(File.read(root <> "/repo/src/main.ts")), "export const n = 1\n")
  assert_eq(require_error(close(handle, true)), "ARCHIVE_INVALID_HANDLE")
end

test("ABI close reports the first error after the callback stops") do
  let handle = open(parent())
  assert(handle > 0)
  assert_eq(push(handle, Bytes.from_utf8("bad gzip")), false)
  assert_eq(push(handle, require_bytes("1f8b08000000000002")), false)
  assert_eq(require_error(close(handle, false)), "ARCHIVE_GZIP_INVALID")
end

test("ABI releases incomplete attempts") do
  let handle = open(parent())
  assert(handle > 0)
  assert(push(handle, require_bytes("1f8b08000000000002")))
  assert_eq(require_error(close(handle, false)), "ARCHIVE_STREAM_ABORTED")
  assert_eq(push(handle, require_bytes("ffedd4310ec220148061664fc109eca3b676f2304d65688c40008dc7175c4cba38b589e9ff2d8fbc8581fc441b7c93e2d4dcc7d91d73522b90e2dc759f592ca7487bfa9eebdec83088d2a236f048798ce57ab54ff6157ccc7af22e65edf4459b83c27ec4daffd3baab8f4dbacd618d2fe067ffd22ffa377d4bff9ba86f4ef1000000000000000000000000ffeb0d05eeaeec00280000")), false)
end

test("ABI preserves an open error until close") do
  let handle = open(Bytes.from_utf8(""))
  assert(handle > 0)
  assert_eq(push(handle, require_bytes("1f8b08000000000002")), false)
  assert_eq(require_error(close(handle, true)), "ARCHIVE_INVALID_PARENT")
end
