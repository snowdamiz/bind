from Bindings.Codec import zstd_encode, zstd_decode, gzip_encode, gzip_decode

fn require_bytes(result :: Bytes!String) -> Bytes do
  case result do
    Ok(bytes) -> bytes
    Err(message) -> panic(message)
  end
end

fn main() do
  let input = Bytes.from_utf8("codec linkage")
  let limit = Bytes.length(input)
  let zstd = require_bytes(zstd_decode(require_bytes(zstd_encode(input)), limit))
  let gzip = require_bytes(gzip_decode(require_bytes(gzip_encode(input)), limit))
  let expected = Bytes.to_hex(input)
  if Bytes.to_hex(zstd) != expected || Bytes.to_hex(gzip) != expected do
    panic("codec round-trip failed")
  end
  println("zstd and gzip round-trips passed")
end
