from Bindings.Codec import zstd_encode, zstd_decode

fn require_bytes(result :: Bytes!String) -> Bytes do
  case result do
    Ok(bytes) -> bytes
    Err(message) -> panic(message)
  end
end

fn main() do
  let input = Bytes.from_utf8("codec linkage")
  let limit = Bytes.length(input)
  let decoded = require_bytes(zstd_decode(require_bytes(zstd_encode(input)), limit))
  if Bytes.to_hex(decoded) != Bytes.to_hex(input) do
    panic("zstd round-trip failed")
  end
  println("zstd round-trip passed")
end
