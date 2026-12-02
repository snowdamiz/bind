pub struct Input do
  raw :: Bytes
  bytes :: List<Int>
  size :: Int
end

pub fn input(value :: String) -> Input do
  let raw = Bytes.from_utf8(value)
  Input { raw: raw, bytes: Bytes.to_list(raw), size: Bytes.length(raw) }
end

pub fn byte(source :: Input, at :: Int) -> Int do
  if at < 0 || at >= source.size do
    -1
  else
    List.get(source.bytes, at)
  end
end

pub fn text(source :: Input, start :: Int, stop :: Int) -> String!String do
  let bytes = Bytes.slice(source.raw, start, stop - start)?
  Bytes.to_utf8(bytes)
end

pub fn digit(c :: Int) -> Bool do
  c >= 48 && c <= 57
end

pub fn alpha(c :: Int) -> Bool do
  (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
end

pub fn alnum(c :: Int) -> Bool do
  alpha(c) || digit(c)
end

pub fn hex(c :: Int) -> Bool do
  digit(c) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102)
end

pub fn word(c :: Int) -> Bool do
  alnum(c) || c == 95
end

pub fn space(c :: Int) -> Bool do
  c == 32 || c == 9 || c == 10 || c == 13
end

pub fn horizontal(c :: Int) -> Bool do
  c == 32 || c == 9
end

pub fn run(source :: Input, at :: Int, accepts) -> Int do
  if at < source.size && accepts(byte(source, at)) do
    run(source, at + 1, accepts)
  else
    at
  end
end

pub fn fixed(source :: Input, at :: Int, stop :: Int, accepts) -> Bool do
  if at == stop do
    true
  else if at >= source.size || !accepts(byte(source, at)) do
    false
  else
    fixed(source, at + 1, stop, accepts)
  end
end

fn prefix_at(source :: Input, at :: Int, prefix :: Input, offset :: Int) -> Bool do
  if offset == prefix.size do
    true
  else if byte(source, at + offset) != byte(prefix, offset) do
    false
  else
    prefix_at(source, at, prefix, offset + 1)
  end
end

pub fn starts_bytes(source :: Input, at :: Int, prefix :: Input) -> Bool do
  prefix_at(source, at, prefix, 0)
end

pub fn starts(source :: Input, at :: Int, prefix :: String) -> Bool do
  starts_bytes(source, at, input(prefix))
end

pub fn quote_end(source :: Input, at :: Int, quote :: Int) -> Int do
  let c = byte(source, at)
  if c == quote || at >= source.size do
    at
  else if c == 92 && at + 1 < source.size do
    quote_end(source, at + 2, quote)
  else
    quote_end(source, at + 1, quote)
  end
end
