pub struct Token do
  text :: String
  start :: Int
  stop :: Int
end

pub struct TextBody do
  raw :: Bytes
  bytes :: List<Int>
  tokens :: List<Token>
  size :: Int
  count :: Int
end

fn get_byte(bytes :: List<Int>, index :: Int) -> Int do
  if index < 0 || index >= List.length(bytes) do
    -1
  else
    List.get(bytes, index)
  end
end

pub fn byte_at(body :: TextBody, index :: Int) -> Int do
  get_byte(body.bytes, index)
end

fn separator_width(bytes :: List<Int>, index :: Int) -> Int do
  let first = get_byte(bytes, index)
  if (first >= 9 && first <= 13) || first == 32 || first == 44 || first == 61 do
    return 1
  end
  if first < 194 do
    return 0
  end
  # Remaining Unicode White_Space code points, in UTF-8.
  let second = get_byte(bytes, index + 1)
  let third = get_byte(bytes, index + 2)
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

fn starts_token(bytes :: List<Int>, index :: Int) -> Bool do
  let byte = get_byte(bytes, index)
  if (byte >= 128 && byte < 192) || separator_width(bytes, index) > 0 do
    return false
  end
  index == 0
    || separator_width(bytes, index - 1) == 1
    || separator_width(bytes, index - 2) == 2
    || separator_width(bytes, index - 3) == 3
end

fn token_stop(bytes :: List<Int>, index :: Int, size :: Int) -> Int do
  if index == size || separator_width(bytes, index) > 0 do
    index
  else
    token_stop(bytes, index + 1, size)
  end
end

pub fn slice_text(raw :: Bytes, start :: Int, stop :: Int) -> String do
  # Every caller supplies UTF-8 boundaries from the tokenizer or an ASCII closer.
  case slice_utf8(raw, start, stop) do
    Ok(text) -> text
    Err(reason) -> panic(reason)
  end
end

fn slice_utf8(raw :: Bytes, start :: Int, stop :: Int) -> String!String do
  let bytes = Bytes.slice(raw, start, stop - start)?
  Bytes.to_utf8(bytes)
end

pub fn tokenize(body :: String) -> TextBody!String do
  let raw = Bytes.from_utf8(body)
  let size = Bytes.length(raw)
  if size > 65536 do
    return Err("matcher body exceeds 65536 bytes")
  end
  let bytes = Bytes.to_list(raw)
  let tokens = for start in 0..size when starts_token(bytes, start) do
    let stop = token_stop(bytes, start + 1, size)
    Token { text: slice_text(raw, start, stop), start: start, stop: stop }
  end
  Ok(TextBody { raw: raw, bytes: bytes, tokens: tokens, size: size, count: List.length(tokens) })
end

# Resolve a structured lexer's byte boundary to the next trie cursor.
pub fn after_token_at(body :: TextBody, stop :: Int, low :: Int, high :: Int) -> Option<Int> do
  if low >= high do
    return None
  end
  let mid = low + (high - low) / 2
  let token = List.get(body.tokens, mid)
  if token.stop == stop do
    Some(mid + 1)
  else if token.stop < stop do
    after_token_at(body, stop, mid + 1, high)
  else
    after_token_at(body, stop, low, mid)
  end
end
