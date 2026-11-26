from RecordJson import (
  JsonValue,
  parse_json_value
)
from ParserRuntime.Cursor import (
  ScanInput,
  ascii_space,
  byte,
  digit,
  find_literal,
  hex_digit,
  lower_alpha,
  number_end,
  scan_while,
  scan_input,
  slice
)
from ParserRuntime.Address import ip_hole_end
from ParserRuntime.Timestamp import time_hole_end

pub type ParserCapture do
  CapturedText(String)
  CapturedJson(String, JsonValue)
  CapturedValue(JsonValue)
end

pub type ParserHoleClass do
  Word
  IntegerHole
  FloatHole
  Uuid
  HexHole
  Ip
  TimeHole
  Quoted
  JsonHole
  Until
  Rest
end

fn uuid_end(src :: ScanInput, at :: Int) -> Int do
  let stop = at + 36
  if stop > src.size do
    return at
  end
  for i in 0..36 do
    let c = byte(src, at + i)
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

fn hex_end(src :: ScanInput, at :: Int, limit :: Int) -> Int do
  let x = byte(src, at + 1)
  let start = if at + 2 <= limit && byte(src, at) == 48 && (x == 120 || x == 88) do
    at + 2
  else
    at
  end
  let stop = scan_while(src, start, limit, hex_digit)
  if stop == start do
    at
  else
    stop
  end
end

fn quoted_end(src :: ScanInput, at :: Int, quote :: Int) -> Int do
  if at >= src.size do
    return -1
  end
  let c = byte(src, at)
  if c == quote do
    return at + 1
  end
  if c == 92 do
    quoted_end(src, at + 2, quote)
  else
    quoted_end(src, at + 1, quote)
  end
end

# Combine equal-sized groups so repeated escapes do not repeatedly copy the
# output prefix on the pinned runtime's immutable list implementation.
fn add_quote_parts(chunks :: List<List<String>>, parts :: List<String>) -> List<List<String>> do
  if List.length(chunks) == 0 do
    return [parts]
  end
  let head = List.head(chunks)
  if List.length(head) == List.length(parts) do
    add_quote_parts(List.tail(chunks), head ++ parts)
  else
    [parts] ++ chunks
  end
end

# A single-quoted hole uses the JSON escape vocabulary plus an escaped
# apostrophe. Convert its string literal delimiters before JSON unescaping.
fn single_parts(src :: ScanInput,
  at :: Int,
  start :: Int,
  stop :: Int,
  chunks :: List<List<String>>) -> List<String>!String do
  if at == stop do
    let tail = slice(src, start, stop)?
    return Ok(List.flatten(List.reverse([[tail]] ++ chunks)))
  end
  let c = byte(src, at)
  if c == 34 || (c == 92 && byte(src, at + 1) == 39) do
    let prefix = slice(src, start, at)?
    let (next, escape) = if c == 34 do
      (at + 1, "\\\"")
    else
      (at + 2, "'")
    end
    single_parts(src, next, next, stop, add_quote_parts(chunks, [prefix, escape]))
  else if c == 92 do
    single_parts(src, at + 2, start, stop, chunks)
  else
    single_parts(src, at + 1, start, stop, chunks)
  end
end

fn quoted_value(src :: ScanInput, start :: Int, stop :: Int, quote :: Int) -> String!String do
  let encoded = if quote == 34 do
    slice(src, start, stop)?
  else
    let parts = single_parts(src, start + 1, start + 1, stop - 1, [])?
    "\"" <> String.join(parts, "") <> "\""
  end
  let decoded = Json.parse(encoded)?
  Json.as_string(decoded)
end

fn json_end(src :: ScanInput, at :: Int, depth :: Int) -> Int do
  if at >= src.size || depth > 129 do
    return -1
  end
  case byte(src, at) do
    34 ->
      let stop = quoted_end(src, at + 1, 34)
      if stop < 0 do
        -1
      else
        json_end(src, stop, depth)
      end
    123 -> json_end(src, at + 1, depth + 1)
    91 -> json_end(src, at + 1, depth + 1)
    125 ->
      if depth == 1 do
        at + 1
      else
        json_end(src, at + 1, depth - 1)
      end
    93 ->
      if depth == 1 do
        at + 1
      else
        json_end(src, at + 1, depth - 1)
      end
    _ -> json_end(src, at + 1, depth)
  end
end

fn token_kind_end(src :: ScanInput, at :: Int) -> Int do
  if !lower_alpha(byte(src, at)) do
    return at
  end
  scan_while(src, at + 1, src.size, fn c -> lower_alpha(c) || digit(c) || c == 95 end)
end

# Return the length of a replacement token prefix. A final HMAC tag has 16
# hex digits. Descriptive tags, such as secret:jwt, are mask markers.
pub fn token_end(src :: ScanInput, at :: Int) -> Int do
  if byte(src, at) != 60 do
    return at
  end
  let kind = token_kind_end(src, at + 1)
  if kind == at + 1 do
    return at
  end
  case byte(src, kind) do
    62 -> kind + 1
    58 ->
      let stop = scan_while(src,
        kind + 1,
        src.size,
        fn c -> c >= 33 && c <= 126 && c != 60 && c != 62 end)
      if stop > kind + 1 && byte(src, stop) == 62 do
        stop + 1
      else
        at
      end
    _ -> at
  end
end

pub fn token_category(text :: String) -> Int do
  if !String.starts_with(text, "<") || !String.ends_with(text, ">") do
    return 0
  end
  let src = scan_input(text)
  if src.size == 0 || token_end(src, 0) != src.size do
    return 0
  end
  let kind = token_kind_end(src, 1)
  let last = src.size - 1
  if byte(src, kind) == 58 do
    let start = kind + 1
    if (last - start == 16 && scan_while(src, start, last, hex_digit) == last)
      || (byte(src, start) == 126
        && last - start == 65
        && scan_while(src, start + 1, last, hex_digit) == last) do
      return 2
    end
  end
  1
end

pub fn scan_hole(src :: ScanInput,
  at :: Int,
  class :: ParserHoleClass,
  next :: Option<String>) -> (Int, ParserCapture)!String do
  let token = token_end(src, at)
  let token_matches = case class do
    Rest -> token == src.size
    _ -> true
  end
  if token > at && token_matches do
    let captured = slice(src, at, token)?
    return Ok((token, CapturedText(captured)))
  end
  case class do
    Rest ->
      let captured = slice(src, at, src.size)?
      Ok((src.size, CapturedText(captured)))
    Until ->
      let lit = Option.ok_or(next, "until requires a literal")?
      let stop = find_literal(src, at, lit, 32, src.size)?
      let captured = slice(src, at, stop)?
      Ok((stop, CapturedText(captured)))
    Quoted ->
      let quote = byte(src, at)
      if quote != 34 && quote != 39 do
        return Err("expected quote")
      end
      let stop = quoted_end(src, at + 1, quote)
      if stop < 0 do
        return Err("unclosed quote")
      end
      let captured = quoted_value(src, at, stop, quote)?
      Ok((stop, CapturedText(captured)))
    JsonHole ->
      let c = byte(src, at)
      if c != 123 && c != 91 do
        return Err("expected JSON object or array")
      end
      let stop = json_end(src, at + 1, 1)
      if stop < 0 do
        return Err("unclosed JSON")
      end
      let encoded = slice(src, at, stop)?
      let captured = parse_json_value(encoded)?
      Ok((stop, CapturedJson(encoded, captured)))
    _ -> scan_scalar(src, at, class, next)
  end
end

fn scan_scalar(src :: ScanInput,
  at :: Int,
  class :: ParserHoleClass,
  next :: Option<String>) -> (Int, ParserCapture)!String do
  let stop = case class do
    Uuid -> uuid_end(src, at)
    TimeHole -> time_hole_end(src, at)
    _ ->
      # A variable-width lexer only sees the bytes before its following literal.
      let limit = case next do
        Some(lit) -> find_literal(src, at, lit, 32, src.size)?
        None -> src.size
      end
      case class do
        Word -> scan_while(src, at, limit, fn c -> !ascii_space(c) end)
        IntegerHole -> number_end(src, at, limit, false)
        FloatHole -> number_end(src, at, limit, true)
        HexHole -> hex_end(src, at, limit)
        Ip -> ip_hole_end(src, at, limit)
        _ -> at
      end
  end
  if stop <= at do
    return Err("hole did not match")
  end
  let captured = slice(src, at, stop)?
  Ok((stop, CapturedText(captured)))
end
