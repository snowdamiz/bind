from Bindings.Codec import zstd_encode, zstd_decode, gzip_encode, gzip_decode

fn from_hex(hex :: String) -> Bytes do
  case Bytes.from_hex(hex) do
    Ok(bytes) -> bytes
    Err(_) -> panic("invalid hex fixture")
  end
end

fn require_bytes(result :: Bytes!String) -> Bytes do
  case result do
    Ok(bytes) -> bytes
    Err(message) -> panic(message)
  end
end

fn require_error(result :: Bytes!String) -> String do
  case result do
    Ok(_) -> panic("expected a codec error")
    Err(message) -> message
  end
end

test("zstd round-trips binary Bytes at the exact output limit") do
  let input = from_hex("0001ff8000")
  let encoded = require_bytes(zstd_encode(input))
  assert(String.starts_with(Bytes.to_hex(encoded), "28b52ffd"))
  let decoded = require_bytes(zstd_decode(encoded, Bytes.length(input)))
  assert_eq(Bytes.to_hex(decoded), Bytes.to_hex(input))
end

test("zstd round-trips empty Bytes with a zero limit") do
  let encoded = require_bytes(zstd_encode(Bytes.empty()))
  assert_eq(Bytes.length(require_bytes(zstd_decode(encoded, 0))), 0)
end

test("zstd rejects a compressed payload larger than the output limit") do
  let encoded = from_hex("28b52ffd04584d00001000000100fbf70116dbbbd832")
  assert_eq(Bytes.length(require_bytes(zstd_decode(encoded, 4096))), 4096)
  assert_eq(require_error(zstd_decode(encoded, 4095)), "ZSTD_OUTPUT_TOO_LARGE")
end

test("zstd applies the output limit across concatenated frames") do
  let encoded = from_hex("28b52ffd045829000068656c6c6fa36d9f8828b52ffd045829000068656c6c6fa36d9f88")
  let decoded = require_bytes(zstd_decode(encoded, 10))
  assert_eq(Bytes.to_hex(decoded), "68656c6c6f68656c6c6f")
  assert_eq(require_error(zstd_decode(encoded, 5)), "ZSTD_OUTPUT_TOO_LARGE")
end

test("zstd rejects a frame requesting a 32 MiB decoder window") do
  let wide_window = from_hex("28b52ffd047829000068656c6c6fa36d9f88")
  let wide_window_with_size = from_hex("28b52ffd84780500000029000068656c6c6fa36d9f88")
  assert_eq(require_error(zstd_decode(wide_window, 5)), "ZSTD_DECODE_FAILED")
  assert_eq(require_error(zstd_decode(wide_window_with_size, 5)), "ZSTD_DECODE_FAILED")
end

test("zstd rejects invalid limits and invalid or incomplete streams") do
  let encoded = from_hex("28b52ffd045829000068656c6c6fa36d9f88")
  let truncated = from_hex("28b52ffd045829000068656c6c6fa36d9f")
  let trailing_garbage = from_hex("28b52ffd045829000068656c6c6fa36d9f8800")
  assert_eq(require_error(zstd_decode(encoded, -1)), "ZSTD_INVALID_LIMIT")
  assert_eq(require_error(zstd_decode(encoded, 16777217)), "ZSTD_INVALID_LIMIT")
  assert_eq(require_error(zstd_decode(Bytes.empty(), 0)), "ZSTD_DECODE_FAILED")
  assert_eq(require_error(zstd_decode(Bytes.from_utf8("garbage"), 5)), "ZSTD_DECODE_FAILED")
  assert_eq(require_error(zstd_decode(truncated, 5)), "ZSTD_DECODE_FAILED")
  assert_eq(require_error(zstd_decode(trailing_garbage, 5)), "ZSTD_DECODE_FAILED")
end

test("gzip round-trips binary Bytes at the exact output limit") do
  let input = from_hex("0001ff8000")
  let encoded = require_bytes(gzip_encode(input))
  assert(String.starts_with(Bytes.to_hex(encoded), "1f8b08"))
  let decoded = require_bytes(gzip_decode(encoded, Bytes.length(input)))
  assert_eq(Bytes.to_hex(decoded), Bytes.to_hex(input))
end

test("gzip round-trips empty Bytes with a zero limit") do
  let encoded = require_bytes(gzip_encode(Bytes.empty()))
  assert_eq(Bytes.length(require_bytes(gzip_decode(encoded, 0))), 0)
  let nonempty = require_bytes(gzip_encode(Bytes.from_utf8("hello")))
  assert_eq(require_error(gzip_decode(nonempty, 0)), "GZIP_OUTPUT_TOO_LARGE")
end

test("gzip decodes an external fixture and caps a high expansion stream") do
  let hello = from_hex("1f8b08000000000002ffcb48cdc9c9070086a6103605000000")
  let zeros = from_hex("1f8b08000000000002ffedc1010d000000c2a0f74f6d0f0714000000f06e11001cc700100000")
  assert_eq(Bytes.to_hex(require_bytes(gzip_decode(hello, 5))), "68656c6c6f")
  assert_eq(Bytes.length(require_bytes(gzip_decode(zeros, 4096))), 4096)
  assert_eq(require_error(gzip_decode(zeros, 4095)), "GZIP_OUTPUT_TOO_LARGE")
end

test("gzip applies the output limit across concatenated members") do
  let member = "1f8b08000000000002ffcb48cdc9c9070086a6103605000000"
  let encoded = from_hex("#{member}#{member}")
  let decoded = require_bytes(gzip_decode(encoded, 10))
  assert_eq(Bytes.to_hex(decoded), "68656c6c6f68656c6c6f")
  assert_eq(require_error(gzip_decode(encoded, 5)), "GZIP_OUTPUT_TOO_LARGE")
end

test("gzip rejects invalid limits, bad checksums, truncated streams, and trailing garbage") do
  let member = "1f8b08000000000002ffcb48cdc9c9070086a6103605000000"
  let encoded = from_hex(member)
  let truncated = from_hex("1f8b08000000000002ffcb48cdc9c9070086a61036050000")
  let bad_crc = from_hex("1f8b08000000000002ffcb48cdc9c9070087a6103605000000")
  assert_eq(require_error(gzip_decode(encoded, -1)), "GZIP_INVALID_LIMIT")
  assert_eq(require_error(gzip_decode(encoded, 16777217)), "GZIP_INVALID_LIMIT")
  assert_eq(require_error(gzip_decode(Bytes.empty(), 0)), "GZIP_DECODE_FAILED")
  assert_eq(require_error(gzip_decode(Bytes.from_utf8("garbage"), 5)), "GZIP_DECODE_FAILED")
  assert_eq(require_error(gzip_decode(truncated, 5)), "GZIP_DECODE_FAILED")
  assert_eq(require_error(gzip_decode(bad_crc, 5)), "GZIP_DECODE_FAILED")
  assert_eq(require_error(gzip_decode(from_hex("#{member}00"), 5)), "GZIP_DECODE_FAILED")
end
