from Source import Source, byte, slice

fn hex(c :: Int) -> Int do
  if c >= 48 && c <= 57 do
    c - 48
  else if c >= 65 && c <= 70 do
    c - 55
  else if c >= 97 && c <= 102 do
    c - 87
  else
    -1
  end
end

fn hex_digits(source :: Source, at :: Int, stop :: Int, value :: Int) -> Int!String do
  if at == stop do
    return Ok(value)
  end
  let digit = hex(byte(source, at))
  if digit < 0 || value > 1114111 do
    return Err("invalid hexadecimal escape")
  end
  hex_digits(source, at + 1, stop, value * 16 + digit)
end

fn utf8_octets(value :: Int) -> List<Int> do
  let last = 128 + value % 64
  if value < 128 do
    [value]
  else if value < 2048 do
    [192 + value / 64, last]
  else if value < 65536 do
    [224 + value / 4096, 128 + value / 64 % 64, last]
  else
    [240 + value / 262144, 128 + value / 4096 % 64, 128 + value / 64 % 64, last]
  end
end

fn scalar(value :: Int) -> String!String do
  if value > 1114111 || (value >= 55296 && value <= 57343) do
    return Err("escape does not encode a Unicode scalar")
  end
  case Bytes.from_list(utf8_octets(value)) do
    Ok(bytes) -> Bytes.to_utf8(bytes)
    Err(_) -> Err("invalid Unicode bytes")
  end
end

fn brace_end(source :: Source, at :: Int, stop :: Int) -> Int!String do
  if at >= stop do
    return Err("unclosed Unicode escape")
  end
  if byte(source, at) == 125 do
    return Ok(at)
  end
  brace_end(source, at + 1, stop)
end

fn unicode_escape(source :: Source, at :: Int, stop :: Int) -> (String, Int)!String do
  if byte(source, at) == 123 do
    let close = brace_end(source, at + 1, stop)?
    if close == at + 1 do
      return Err("empty Unicode escape")
    end
    let value = hex_digits(source, at + 1, close, 0)?
    return Ok((scalar(value)?, close + 1))
  end
  let next = at + 4
  if next > stop do
    return Err("short Unicode escape")
  end
  let value = hex_digits(source, at, next, 0)?
  if value >= 55296
    && value <= 56319
    && next + 6 <= stop
    && byte(source, next) == 92
    && byte(source, next + 1) == 117 do
    let low = hex_digits(source, next + 2, next + 6, 0)?
    if low >= 56320 && low <= 57343 do
      return Ok((scalar(65536 + (value - 55296) * 1024 + low - 56320)?, next + 6))
    end
  end
  Ok((scalar(value)?, next))
end

fn escape(source :: Source, at :: Int, stop :: Int) -> (String, Int)!String do
  let next = at + 1
  let c = byte(source, at)
  case c do
    10 -> Ok(("", next))
    13 -> if byte(source, next) == 10 do
      Ok(("", next + 1))
    else
      Ok(("", next))
    end
    98 -> Ok(("\u{0008}", next))
    102 -> Ok(("\u{000C}", next))
    110 -> Ok(("\n", next))
    114 -> Ok(("\r", next))
    116 -> Ok(("\t", next))
    118 -> Ok(("\u{000B}", next))
    117 -> unicode_escape(source, next, stop)
    120 ->
      if next + 2 > stop do
        return Err("short hexadecimal escape")
      end
      Ok((scalar(hex_digits(source, next, next + 2, 0)?)?, next + 2))
    48 ->
      let following = byte(source, next)
      if following >= 48 && following <= 57 do
        return Err("legacy numeric escape")
      end
      Ok(("\0", next))
    _ ->
      if c < 0 || c >= 128 || (c >= 49 && c <= 57) do
        return Err("unsupported string escape")
      end
      Ok((slice(source, at, next)?, next))
  end
end

fn cook_parts(source :: Source,
  start :: Int,
  at :: Int,
  stop :: Int,
  parts :: List<String>) -> String!String do
  if at >= stop do
    return Ok(String.join(List.reverse([slice(source, start, stop)?] ++ parts), ""))
  end
  let c = byte(source, at)
  if c == 92 || c == 13 do
    let raw = slice(source, start, at)?
    let (cooked, next) = if c == 92 do
      escape(source, at + 1, stop)?
    else if byte(source, at + 1) == 10 do
      ("\n", at + 2)
    else
      ("\n", at + 1)
    end
    return cook_parts(source, next, next, stop, [cooked, raw] ++ parts)
  end
  cook_parts(source, start, at + 1, stop, parts)
end

pub fn cook(source :: Source, start :: Int, stop :: Int) -> String!String do
  cook_parts(source, start, start, stop, [])
end
