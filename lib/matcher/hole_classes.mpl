from MatchTime import time_ends
from MatchTokens import slice_text
from ParserRuntime.Address import ip_hole_end
from ParserRuntime.Cursor import (
  ScanInput,
  byte,
  digit,
  hex_digit,
  lower_alpha,
  number_end,
  scan_while
)
from ParserRuntime.Scan import token_end

pub type HoleClass do
  Uuid
  Ip
  Time
  Quoted
  JsonValue
  Integer
  Decimal
  Hex
  Word
  Until
  Rest
end deriving(Eq, Hash)

pub fn wildcard_order() -> List<HoleClass> do
  [Uuid, Ip, Time, Quoted, JsonValue, Integer, Decimal, Hex, Word, Until, Rest]
end

fn uuid_stop(source :: ScanInput, at :: Int, limit :: Int) -> Int do
  let stop = at + 36
  if stop > limit do
    return at
  end
  for i in 0..36 do
    let c = byte(source, at + i)
    if i == 8 || i == 13 || i == 18 || i == 23 do
      if c != 45 do
        return at
      end
    else if !hex_digit(c) do
      return at
    end
  end
  stop
end

fn hex_stop(source :: ScanInput, at :: Int, limit :: Int) -> Int do
  let x = byte(source, at + 1)
  let start = if at + 2 <= limit && byte(source, at) == 48 && (x == 120 || x == 88) do
    at + 2
  else
    at
  end
  let stop = scan_while(source, start, limit, hex_digit)
  if stop == start do
    at
  else
    stop
  end
end

fn number_stop(source :: ScanInput, at :: Int, limit :: Int, decimal :: Bool) -> Int do
  let stop = number_end(source, at, limit, decimal)
  if stop == at do
    return at
  end
  let text = slice_text(source, at, stop)
  let valid = if decimal do
    case String.to_float(text) do
      Some(value) -> value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308
      None -> false
    end
  else
    case String.to_int(text) do
      Some(_) -> true
      None -> false
    end
  end
  if valid do
    stop
  else
    at
  end
end

fn quoted_stop(source :: ScanInput, at :: Int, quote :: Int) -> Int do
  if at >= source.size do
    return -1
  end
  case byte(source, at) do
    92 -> quoted_stop(source, at + 2, quote)
    c when c == quote -> at + 1
    _ -> quoted_stop(source, at + 1, quote)
  end
end

fn json_stop(source :: ScanInput, at :: Int, depth :: Int) -> Int do
  if depth == 0 do
    return at
  end
  if at < 0 || at >= source.size || depth > 128 do
    return -1
  end
  case byte(source, at) do
    34 -> json_stop(source, quoted_stop(source, at + 1, 34), depth)
    91 -> json_stop(source, at + 1, depth + 1)
    123 -> json_stop(source, at + 1, depth + 1)
    93 -> json_stop(source, at + 1, depth - 1)
    125 -> json_stop(source, at + 1, depth - 1)
    _ -> json_stop(source, at + 1, depth)
  end
end

fn structured_stop(class :: HoleClass, source :: ScanInput, at :: Int) -> Int do
  let first = byte(source, at)
  case class do
    Quoted when first == 34 || first == 39 -> quoted_stop(source, at + 1, first)
    JsonValue when first == 91 || first == 123 ->
      let stop = json_stop(source, at + 1, 1)
      if stop <= at do
        return at
      end
      case Json.parse(slice_text(source, at, stop)) do
        Ok(_) -> stop
        Err(_) -> at
      end
    _ -> at
  end
end

fn lower_hex(c :: Int) -> Bool do
  digit(c) || (c >= 97 && c <= 102)
end

pub fn redaction_stop(source :: ScanInput, at :: Int, limit :: Int) -> Int do
  let stop = token_end(source, at)
  if stop <= at || stop > limit do
    return at
  end
  let kind_end = scan_while(source, at + 1, stop - 1, fn c -> c != 58 end)
  let kind = slice_text(source, at + 1, kind_end)
  let bare = kind_end == stop - 1
  let valid = case kind do
    "email" | "phone" ->
      let start = kind_end + 1
      let extended = byte(source, start) == 126
      let tag_start = if extended do
        start + 1
      else
        start
      end
      let size = if extended do
        64
      else
        16
      end
      bare
        || (stop - 1 - tag_start == size
          && scan_while(source, tag_start, stop - 1, lower_hex) == stop - 1)
    "secret" ->
      let start = kind_end + 1
      !bare
        && lower_alpha(byte(source, start))
        && scan_while(source,
          start + 1,
          stop - 1,
          fn c -> lower_alpha(c) || digit(c) || c == 95 end) == stop - 1
    "card" | "us_ssn" | "ip" | "long_digits" | "name" | "address" | "free_text" -> bare
    _ -> false
  end
  if valid do
    stop
  else
    at
  end
end

pub fn typed_ends(class :: HoleClass, source :: ScanInput, at :: Int, limit :: Int) -> List<Int> do
  if class == HoleClass.Time do
    return time_ends(source, at)
  end
  let stop = case class do
    Uuid -> uuid_stop(source, at, limit)
    Ip -> ip_hole_end(source, at, limit)
    Integer -> number_stop(source, at, limit, false)
    Decimal -> number_stop(source, at, limit, true)
    Hex -> hex_stop(source, at, limit)
    _ -> structured_stop(class, source, at)
  end
  if stop > at do
    [stop]
  else
    []
  end
end
