from Redact.Lexer import Input, alpha, byte, digit, hex, input, quote_end, run, text
from Redact.Personal import ip

pub type TokenKind do
  Literal
  Number
  Uuid
  Hex
  Identifier
  Ip
  Time
  Quoted
  JsonValue
  Wildcard
  Span
end deriving(Eq)

pub struct Token do
  kind :: TokenKind
  text :: String
  space_before :: Bool
end

## Byte offsets in the original, unmodified message, before class masking.
## Token's persisted shape stays unchanged.
pub struct TokenSpan do
  token :: Token
  start :: Int
  stop :: Int
end

pub fn max_body_bytes() -> Int do
  4096
end

fn fragment(source :: Input, start :: Int, stop :: Int) -> String do
  case text(source, start, stop) do
    Ok(value) -> value
    Err(_) -> ""
  end
end

## UTF-8 White_Space, matching the scorer and matcher. Comma and equals
## remain literal syntax tokens in Drain rather than gaps.
pub fn whitespace_width(first :: Int, second :: Int, third :: Int) -> Int do
  if first == 32 || (first >= 9 && first <= 13) do
    return 1
  end
  case first do
    194 when second == 133 || second == 160 -> 2
    225 when second == 154 && third == 128 -> 3
    226 when second == 128
      && ((third >= 128 && third <= 138) || third == 168 || third == 169 || third == 175) -> 3
    226 when second == 129 && third == 159 -> 3
    227 when second == 128 && third == 128 -> 3
    _ -> 0
  end
end

fn space_width(source :: Input, at :: Int) -> Int do
  whitespace_width(byte(source, at), byte(source, at + 1), byte(source, at + 2))
end

fn skip_space(source :: Input, at :: Int) -> Int do
  let width = space_width(source, at)
  if width == 0 do
    at
  else
    skip_space(source, at + width)
  end
end

fn separator(c :: Int) -> Bool do
  c == 61 || c == 44
end

fn word_end(source :: Input, at :: Int) -> Int do
  let c = byte(source, at)
  if at == source.size || space_width(source, at) > 0 || separator(c) do
    return at
  end
  if c == 58 do
    # A colon also separates a named value from a joined number. Recheck
    # the remainder through the ordinary class lexer (including units).
    # IP addresses and timestamps have already had first refusal.
    let next = byte(source, at + 1)
    let after_sign = byte(source, at + 2)
    let named = at > 0 && (alpha(byte(source, at - 1)) || byte(source, at - 1) == 95)
    if at + 1 == source.size
      || space_width(source, at + 1) > 0
      || named
        && (digit(next)
          || (next == 43 || next == 45)
            && (digit(after_sign) || after_sign == 46 && digit(byte(source, at + 3)))
          || next == 46 && digit(after_sign)) do
      return at
    end
  end
  word_end(source, at + 1)
end

fn token(kind :: TokenKind, value :: String, gap :: Bool) -> Token do
  Token { kind: kind, text: value, space_before: gap }
end

## Upgrade literals written before prefixed identifiers had their own token kind.
pub fn classify_identifier(item :: Token) -> Token do
  let value = item.text
  # Postgres uses the same rule to index legacy pattern routes before they are read.
  if item.kind == TokenKind.Literal
    && String.length(value) >= 6
    && (String.contains(value, "_") || String.contains(value, "-")) do
    case Regex.captures(~r/\A([A-Za-z][A-Za-z0-9]*[_-])(?:[0-9]{4,}|[0-9a-fA-F]{5,})\z/, value) do
      Some(parts) -> return token(Identifier, List.get(parts, 1), item.space_before)
      None -> ()
    end
  end
  item
end

fn closing(c :: Int) -> Int do
  case c do
    91 -> 93
    123 -> 125
    _ -> -1
  end
end

fn container_end(source :: Input, at :: Int, expected :: Int, outer :: List<Int>) -> Int do
  if at == source.size do
    return -1
  end
  let c = byte(source, at)
  if c == expected do
    if List.length(outer) == 0 do
      return at + 1
    end
    return container_end(source, at + 1, List.head(outer), List.tail(outer))
  end
  if c == 93 || c == 125 do
    return -1
  end
  if closing(c) >= 0 do
    if List.length(outer) == 32 do
      return -1
    end
    return container_end(source, at + 1, closing(c), [expected] ++ outer)
  end
  if c == 34 do
    let stop = quote_end(source, at + 1, c)
    if stop == source.size do
      return -1
    end
    return container_end(source, stop + 1, expected, outer)
  end
  container_end(source, at + 1, expected, outer)
end

fn json_end(source :: Input, at :: Int) -> Int do
  let stop = container_end(source, at + 1, closing(byte(source, at)), [])
  if stop > at do
    case Json.parse(fragment(source, at, stop)) do
      Ok(_) -> stop
      Err(_) -> at
    end
  else
    at
  end
end

# The canonical corpus uses [dd/Mon/yyyy:HH:mm:ss +hhmm]. Recognize the
# entire bracketed class, not a prefix ending at its internal space.
# This is lexical classification (including field ranges), not calendar
# arithmetic. Preserve the historical one-digit day spelling too.
fn bracketed_apache_end(source :: Input, at :: Int) -> Int do
  if byte(source, at) != 91 do
    return at
  end
  let stop = if byte(source, at + 2) == 47 do
    at + 27
  else
    at + 28
  end
  if stop > source.size || byte(source, stop - 1) != 93 do
    return at
  end
  let next = byte(source, stop)
  if stop < source.size
    && space_width(source, stop) == 0
    && !separator(next)
    && next != 59
    && next != 58
    && next != 93
    && next != 41
    && next != 125 do
    return at
  end
  if Regex.is_match(~r/\A\[(?:0?[1-9]|[12][0-9]|3[01])\/(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\/[0-9]{4}:(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] [+-](?:[01][0-9]|2[0-3])[0-5][0-9]\]\z/,
    fragment(source, at, stop)) do
    stop
  else
    at
  end
end

# Longer forms precede numeric and IP recognition so one value occupies one token.
fn timestamp_end(source :: Input, at :: Int) -> Int do
  let c = byte(source, at)
  if c == 91 do
    return bracketed_apache_end(source, at)
  end
  let second = byte(source, at + 1)
  let third = byte(source, at + 2)
  let fourth = byte(source, at + 3)
  let numeric = digit(c)
    && (second == 47 || digit(second) && (third == 47 || byte(source, at + 4) == 45))
  let syslog = alpha(c)
    && alpha(second)
    && alpha(third)
    && fourth == 32
    && (digit(byte(source, at + 4)) || byte(source, at + 4) == 32)
  if !(numeric || syslog) do
    return at
  end
  let stop = if at + 64 < source.size do
    at + 64
  else
    source.size
  end
  let sample = fragment(source, at, run(source, stop, fn b -> b >= 128 && b <= 191 end))
  let pattern = ~r/\A(\d{4}-\d{2}-\d{2}(?:[Tt ]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?(?:[Zz]|[+-]\d{2}:?\d{2})?)?|(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) {1,2}\d{1,2} \d{2}:\d{2}:\d{2}|\d{1,2}\/[A-Z][a-z]{2}\/\d{4}:\d{2}:\d{2}:\d{2} [+-]\d{4})(?:\z|[\s,;:\]\)}])/
  case Regex.captures(pattern, sample) do
    Some(parts) -> at + Bytes.length(Bytes.from_utf8(List.get(parts, 1)))
    None -> at
  end
end

fn ordinary(source :: Input, at :: Int, gap :: Bool) -> (Token, Int) do
  let end_of_word = word_end(source, at)
  let stop = if end_of_word == at do
    at + 1
  else
    end_of_word
  end
  let value = fragment(source, at, stop)
  let first = byte(source, at)
  if hex(first)
    && stop - at == 36
    && Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i, value) do
    return (token(Uuid, "", gap), stop)
  end
  if digit(first) || first == 43 || first == 45 || first == 46 || first >= 128 do
    case Regex.captures(~r/\A([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)(ns|us|µs|ms|s|m|h|B|KB|MB|GB|KiB|MiB|GiB|%)?\z/,
      value) do
      Some(parts) -> return (token(Number, "", gap),
        stop - Bytes.length(Bytes.from_utf8(List.get(parts, 2))))
      None -> ()
    end
  end
  if hex(first)
    && (stop - at >= 8 || first == 48)
    && Regex.is_match(~r/\A(?:0x[0-9a-f]+|[0-9a-f]{8,})\z/i, value) do
    return (token(Hex, "", gap), stop)
  end
  let literal = token(Literal, value, gap)
  if alpha(first) && stop - at >= 6 do
    (classify_identifier(literal), stop)
  else
    (literal, stop)
  end
end

fn next_token(source :: Input, at :: Int, gap :: Bool) -> (Token, Int) do
  let c = byte(source, at)
  if c == 34 || c == 39 do
    let stop = quote_end(source, at + 1, c)
    if stop < source.size do
      return (token(Quoted, "", gap), stop + 1)
    end
  end
  if closing(c) >= 0 do
    let stop = json_end(source, at)
    if stop > at do
      return (token(JsonValue, "", gap), stop)
    end
  end
  let timestamp = timestamp_end(source, at)
  if timestamp > at do
    return (token(Time, "", gap), timestamp)
  end
  if digit(c) || c == 58 || alpha(c) do
    let address = ip(source, at)
    if address > at do
      return (token(Ip, "", gap), address)
    end
  end
  ordinary(source, at, gap)
end

fn scan(source :: Input,
  at :: Int,
  reversed :: List<TokenSpan>,
  mask :: Bool) -> Option<List<TokenSpan>> do
  let start = skip_space(source, at)
  if start == source.size do
    return Some(List.reverse(reversed))
  end
  if List.length(reversed) == 128 do
    return None
  end
  let (item, stop) = next_token(source, start, at > 0 && start > at)
  let retained = if mask || item.kind == TokenKind.Literal do
    item
  else
    token(Literal, fragment(source, start, stop), item.space_before)
  end
  scan(source, stop, [TokenSpan { token: retained, start: start, stop: stop }] ++ reversed, mask)
end

pub fn tokenize(body :: String) -> Option<List<Token>> do
  tokenize_with_masking(body, true)
end

pub fn tokenize_with_masking(body :: String, mask :: Bool) -> Option<List<Token>> do
  case tokenize_spanned(body, mask) do
    Some(items) -> Some(List.map(items, fn item -> item.token end))
    None -> None
  end
end

pub fn tokenize_spanned(body :: String, mask :: Bool) -> Option<List<TokenSpan>> do
  if Bytes.length(Bytes.from_utf8(body)) > max_body_bytes() do
    None
  else
    scan(input(body), 0, [], mask)
  end
end

pub fn render(tokens :: List<Token>) -> String do
  let parts = for item in tokens do
    let prefix = if item.space_before do
      " "
    else
      ""
    end
    case item.kind do
      Literal -> prefix <> item.text
      _ -> prefix <> "<*>"
    end
  end
  String.join(parts, "")
end
