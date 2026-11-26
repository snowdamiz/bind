from ParserRuntime.Cursor import ScanInput, byte, slice

pub struct Token do
  start :: Int
  stop :: Int
end

pub struct TextBody do
  source :: ScanInput
  tokens :: List<Token>
  count :: Int
end

fn separator_width(source :: ScanInput, at :: Int) -> Int do
  let first = byte(source, at)
  if (first >= 9 && first <= 13) || first == 32 || first == 44 || first == 61 do
    return 1
  end
  if first < 194 do
    return 0
  end
  # Remaining Unicode White_Space code points, in UTF-8.
  let second = byte(source, at + 1)
  let third = byte(source, at + 2)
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

pub fn char_start(source :: ScanInput, at :: Int) -> Bool do
  let c = byte(source, at)
  c < 128 || c >= 192
end

fn starts_token(source :: ScanInput, at :: Int) -> Bool do
  char_start(source, at)
    && separator_width(source, at) == 0
    && (at == 0
      || separator_width(source, at - 1) == 1
      || separator_width(source, at - 2) == 2
      || separator_width(source, at - 3) == 3)
end

fn token_stop(source :: ScanInput, at :: Int) -> Int do
  if at == source.size || separator_width(source, at) > 0 do
    at
  else
    token_stop(source, at + 1)
  end
end

pub fn slice_text(source :: ScanInput, start :: Int, stop :: Int) -> String do
  case slice(source, start, stop) do
    Ok(text) -> text
    Err(reason) -> panic(reason)
  end
end

pub fn tokenize(body :: String) -> TextBody!String do
  let raw = Bytes.from_utf8(body)
  let size = Bytes.length(raw)
  if size > 65536 do
    return Err("matcher body exceeds 65536 bytes")
  end
  let source = ScanInput { raw: raw, bytes: Bytes.to_list(raw), size: size }
  let tokens = for start in 0..source.size when starts_token(source, start) do
    Token { start: start, stop: token_stop(source, start + 1) }
  end
  Ok(TextBody { source: source, tokens: tokens, count: List.length(tokens) })
end

pub fn token_at(body :: TextBody, at :: Int, low :: Int, high :: Int) -> Int do
  if low >= high do
    return low
  end
  let mid = low + (high - low) / 2
  if List.get(body.tokens, mid).stop <= at do
    token_at(body, at, mid + 1, high)
  else
    token_at(body, at, low, mid)
  end
end
