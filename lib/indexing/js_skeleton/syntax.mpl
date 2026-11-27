from Source import Source, byte, slice

pub struct Token do
  tag :: String
  text :: String
  start :: Int
  stop :: Int
  children :: List<Token>
end

pub fn word(text :: String) -> Bool do
  Regex.is_match(~r/\A[A-Za-z_$][A-Za-z0-9_$]*\z/, text)
end

fn digit(c :: Int) -> Bool do
  c >= 48 && c <= 57
end

fn name_byte(c :: Int) -> Bool do
  digit(c) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c >= 128
end

fn run(source :: Source, at :: Int, stop :: Int, accepts) -> Int do
  if at < stop && accepts(byte(source, at)) do
    run(source, at + 1, stop, accepts)
  else
    at
  end
end

fn comment_end(source :: Source, at :: Int, stop :: Int) -> Int!String do
  if at + 1 >= stop do
    return Err("unclosed comment")
  end
  if byte(source, at) == 42 && byte(source, at + 1) == 47 do
    return Ok(at + 2)
  end
  comment_end(source, at + 1, stop)
end

fn trivia(source :: Source, at :: Int, stop :: Int) -> Int!String do
  if at >= stop do
    return Ok(at)
  end
  let c = byte(source, at)
  let next = byte(source, at + 1)
  if c == 32 || (c >= 9 && c <= 13) do
    return trivia(source, at + 1, stop)
  end
  if (c == 47 && next == 47) || (at == 0 && c == 35 && next == 33) do
    let end_at = run(source, at + 2, stop, fn b -> b != 10 && b != 13 end)
    return trivia(source, end_at, stop)
  end
  if c == 47 && next == 42 do
    let end_at = comment_end(source, at + 2, stop)?
    return trivia(source, end_at, stop)
  end
  Ok(at)
end

fn after_escape(source :: Source, at :: Int) -> Int do
  if byte(source, at + 1) == 13 && byte(source, at + 2) == 10 do
    at + 3
  else
    at + 2
  end
end

fn quote_end(source :: Source, at :: Int, stop :: Int, quote :: Int) -> Int!String do
  if at >= stop do
    return Err("unclosed string")
  end
  let c = byte(source, at)
  if c == quote do
    return Ok(at + 1)
  end
  if c == 92 do
    return quote_end(source, after_escape(source, at), stop, quote)
  end
  quote_end(source, at + 1, stop, quote)
end

fn group_end(c :: Int) -> Int do
  case c do
    40 -> 41
    91 -> 93
    123 -> 125
    _ -> -1
  end
end

fn operator_size(source :: Source, at :: Int, stop :: Int) -> Int!String do
  let three = if stop - at >= 3 do
    slice(source, at, at + 3)
  else
    Ok("")
  end
  case three do
    Ok(value) ->
      if List.contains(["...", "===", "!==", "**=", "&&=", "||=", "??=", ">>>", "<<=", ">>="],
        value) do
        return Ok(3)
      end
    Err(_) -> ()
  end
  if stop - at >= 2 do
    case slice(source, at, at + 2) do
      Ok(value) ->
        if List.contains([
            "=>",
            "?.",
            "??",
            "++",
            "--",
            "+=",
            "-=",
            "*=",
            "%=",
            "**",
            "&&",
            "||",
            "==",
            "!=",
            "<=",
            ">=",
            "<<",
            ">>",
            "&=",
            "|=",
            "^="
          ],
          value) do
          return Ok(2)
        end
      Err(_) -> ()
    end
  end
  Ok(1)
end

fn token(source :: Source,
  tag :: String,
  start :: Int,
  stop :: Int,
  children :: List<Token>) -> Token!String do
  let text = slice(source, start, stop)?
  Ok(Token { tag: tag, text: text, start: start, stop: stop, children: children })
end

# Merge equal-size lists as tokens arrive to bound aggregate list copying.
fn push_chunk<T>(chunks :: List<List<T>>, part :: List<T>) -> List<List<T>> do
  case chunks do
    previous :: rest ->
      if List.length(previous) == List.length(part) do
        return push_chunk(rest, previous ++ part)
      end
      [part] ++ chunks
    [] -> [part]
  end
end

fn read_group(source :: Source,
  at :: Int,
  stop :: Int,
  closing :: Int,
  depth :: Int,
  chunks :: List<List<Token>>) -> (List<Token>, Int)!String do
  let next = trivia(source, at, stop)?
  if next >= stop do
    if closing == -1 do
      return Ok((List.flatten(List.reverse(chunks)), stop))
    end
    return Err("unclosed group")
  end
  let c = byte(source, next)
  if c == closing do
    return Ok((List.flatten(List.reverse(chunks)), next + 1))
  end
  let item = read_token(source, next, stop, depth)?
  read_group(source, item.stop, stop, closing, depth, push_chunk(chunks, [item]))
end

fn read_template(source :: Source,
  start :: Int,
  at :: Int,
  stop :: Int,
  depth :: Int,
  pieces :: List<Token>) -> Token!String do
  if at >= stop do
    return Err("unclosed template")
  end
  let c = byte(source, at)
  if c == 96 do
    let literal = token(source, "fragment", start, at, [])?
    return token(source, "template_tail", at, at + 1, List.reverse([literal] ++ pieces))
  end
  if c == 92 do
    return read_template(source, start, after_escape(source, at), stop, depth, pieces)
  end
  if c == 36 && byte(source, at + 1) == 123 do
    let literal = token(source, "fragment", start, at, [])?
    let (children, following) = read_group(source, at + 2, stop, 125, depth, [])?
    let substitution = token(source, "substitution", at + 2, following - 1, children)?
    return read_template(source,
      following,
      following,
      stop,
      depth,
      [substitution, literal] ++ pieces)
  end
  read_template(source, start, at + 1, stop, depth, pieces)
end

fn read_token(source :: Source, at :: Int, stop :: Int, depth :: Int) -> Token!String do
  if depth > 128 do
    return Err("syntax nesting exceeds limit")
  end
  let c = byte(source, at)
  let closing = group_end(c)
  if closing != -1 do
    let (children, following) = read_group(source, at + 1, stop, closing, depth + 1, [])?
    let tag = slice(source, at, at + 1)?
    return Ok(Token { tag: tag, text: tag, start: at, stop: following, children: children })
  end
  if c == 96 do
    let tail = read_template(source, at + 1, at + 1, stop, depth + 1, [])?
    return Ok(Token {
      tag: "template",
      text: "`",
      start: at,
      stop: tail.stop,
      children: tail.children
    })
  end
  if c == 34 || c == 39 do
    let following = quote_end(source, at + 1, stop, c)?
    return token(source, "string", at, following, [])
  end
  if name_byte(c) do
    let following = run(source, at + 1, stop, name_byte)
    return token(source, "word", at, following, [])
  end
  # Slash has a grammar-dependent role in JS. Refuse to infer a boundary from it.
  if c == 41 || c == 93 || c == 125 || c == 47 || c == 92 do
    return Err("unsupported token boundary")
  end
  let size = operator_size(source, at, stop)?
  token(source, "punct", at, at + size, [])
end

pub fn tokens(source :: Source, start :: Int, stop :: Int) -> List<Token>!String do
  let (items, _) = read_group(source, start, stop, -1, 0, [])?
  Ok(items)
end

pub fn split(items :: List<Token>, separator :: String) -> List<List<Token>> do
  let (parts, last) = List.reduce(items,
    ([], []),
    fn acc, item do
      let (parts, current) = acc
      if item.text == separator do
        ([List.reverse(current)] ++ parts, [])
      else
        (parts, [item] ++ current)
      end
    end)
  List.reverse([List.reverse(last)] ++ parts)
end

pub fn texts(items :: List<Token>) -> List<String> do
  List.map(items, fn item -> item.text end)
end

pub fn within(items :: List<Token>, at :: Int) -> Option<Token> do
  List.find(items, fn item -> item.start <= at && at < item.stop end)
end

pub fn contains_word(items :: List<Token>, name :: String) -> Bool do
  List.any(items, fn item -> item.text == name || contains_word(item.children, name) end)
end

pub fn scope(items :: List<Token>, at :: Int) -> List<Int> do
  case within(items, at) do
    Some(item) ->
      let enclosing = scope(item.children, at)
      if item.tag == "{" || item.tag == "(" do
        [item.start] ++ enclosing
      else
        enclosing
      end
    None -> []
  end
end
