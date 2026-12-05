fn sample() -> Bytes do
  Bytes.from_utf8("info job started\ninfo café ready\n")
end

fn expect_bytes(result :: Result<Bytes, String>, expected :: Bytes) do
  case result do
    Ok(actual) -> assert_eq(Bytes.to_hex(actual), Bytes.to_hex(expected))
    Err(error) ->
      println(error)
      assert(false)
  end
end

fn gzip_round_trip(raw :: Bytes) -> Result<Bytes, String> do
  let encoded = Gzip.encode(raw)?
  Gzip.decode(encoded, 1024)
end

fn zstd_round_trip(raw :: Bytes) -> Result<Bytes, String> do
  let encoded = Zstd.encode(raw)?
  Zstd.decode(encoded, 1024)
end

fn gzip_streamed(raw :: Bytes) -> Result<Bytes, String> do
  let encoded = Gzip.encode(raw)?
  let split = Bytes.length(encoded) / 2
  let first = Bytes.slice(encoded, 0, split)?
  let second = Bytes.slice(encoded, split, Bytes.length(encoded) - split)?
  let decoder = Gzip.decoder(1024)?
  let a = CodecDecoder.push(decoder, first)?
  let b = CodecDecoder.push(decoder, second)?
  case CodecDecoder.finish(decoder) do
    Ok(_) -> Bytes.concat(a, b)
    Err(error) -> Err(error)
  end
end

fn zstd_streamed(raw :: Bytes) -> Result<Bytes, String> do
  let encoded = Zstd.encode(raw)?
  let split = Bytes.length(encoded) / 2
  let first = Bytes.slice(encoded, 0, split)?
  let second = Bytes.slice(encoded, split, Bytes.length(encoded) - split)?
  let decoder = Zstd.decoder(1024)?
  let a = CodecDecoder.push(decoder, first)?
  let b = CodecDecoder.push(decoder, second)?
  case CodecDecoder.finish(decoder) do
    Ok(_) -> Bytes.concat(a, b)
    Err(error) -> Err(error)
  end
end

test("gzip one-shot round trip preserves the sample bytes") do
  let raw = sample()
  expect_bytes(gzip_round_trip(raw), raw)
end

test("gzip incremental decode preserves the sample bytes and finishes") do
  let raw = sample()
  expect_bytes(gzip_streamed(raw), raw)
end

test("zstd one-shot round trip preserves the sample bytes") do
  let raw = sample()
  expect_bytes(zstd_round_trip(raw), raw)
end

test("zstd incremental decode preserves the sample bytes and finishes") do
  let raw = sample()
  expect_bytes(zstd_streamed(raw), raw)
end
