from Redact.Lexer import (
  Input,
  byte,
  text,
  alpha,
  alnum,
  word,
  space,
  horizontal,
  run,
  quote_end
)

pub struct ContextMatch do
  start :: Int
  stop :: Int
  resume :: Int
  detector :: String
  quote :: Bool
end

pub fn key_detector(key :: String) -> String do
  case String.to_lower(key) do
    "authorization" -> "auth_header"
    "cookie" -> "auth_header"
    "set-cookie" -> "auth_header"
    "password" -> "kv_secret"
    "passwd" -> "kv_secret"
    "secret" -> "kv_secret"
    "token" -> "kv_secret"
    "api_key" -> "kv_secret"
    _ -> ""
  end
end

fn key_char(c :: Int) -> Bool do
  word(c) || c == 45
end

fn key_initial(c :: Int) -> Bool do
  c == 65
    || c == 67
    || c == 80
    || c == 83
    || c == 84
    || c == 97
    || c == 99
    || c == 112
    || c == 115
    || c == 116
end

fn plain_key_end(source :: Input, at :: Int, limit :: Int) -> Int do
  if at < limit && key_char(byte(source, at)) do
    plain_key_end(source, at + 1, limit)
  else
    at
  end
end

fn json_key(source :: Input, at :: Int, start :: Int) -> String!String do
  let encoded = text(source, start, at + 1)?
  let parsed = Json.parse(encoded)?
  Json.as_string(parsed)
end

fn read_key(source :: Input, at :: Int, start :: Int) -> Int do
  let c = byte(source, at)
  if c == 34 do
    at
  else if c < 0 || c < 32 || at - start > 78 do
    -1
  else if c == 92 do
    read_key(source, at + 2, start)
  else
    read_key(source, at + 1, start)
  end
end

fn bare_value(c :: Int) -> Bool do
  c >= 0 && !space(c) && c != 34 && c != 39 && c != 44 && c != 59 && c != 93 && c != 125
end

fn line_value_end(source :: Input, at :: Int, outer_quote :: Int) -> Int do
  let c = byte(source, at)
  if c < 0 || c == 10 || c == 13 || c == outer_quote do
    at
  else if outer_quote != 0 && c == 92 && at + 1 < source.size do
    line_value_end(source, at + 2, outer_quote)
  else
    line_value_end(source, at + 1, outer_quote)
  end
end

fn trim_right(source :: Input, at :: Int, start :: Int) -> Int do
  if at > start && horizontal(byte(source, at - 1)) do
    trim_right(source, at - 1, start)
  else
    at
  end
end

fn compound_end(source :: Input, at :: Int, depth :: Int) -> Int do
  let c = byte(source, at)
  if at >= source.size do
    source.size
  else if c == 34 || c == 39 do
    compound_end(source, quote_end(source, at + 1, c) + 1, depth)
  else if c == 123 || c == 91 do
    compound_end(source, at + 1, depth + 1)
  else if c == 125 || c == 93 do
    if depth == 1 do
      at + 1
    else
      compound_end(source, at + 1, depth - 1)
    end
  else
    compound_end(source, at + 1, depth)
  end
end

fn assignment_value(source :: Input,
  start :: Int,
  detector :: String,
  is_json :: Bool,
  outer_quote :: Int) -> Option<ContextMatch> do
  let c = byte(source, start)
  if c < 0 || c == outer_quote do
    return None
  end
  if c == 34 || c == 39 do
    let stop = quote_end(source, start + 1, c)
    if stop == start + 1 do
      return None
    end
    return Some(ContextMatch {
      start: start + 1,
      stop: stop,
      resume: stop + 1,
      detector: detector,
      quote: false
    })
  end
  let stop = if c == 123 || c == 91 do
    compound_end(source, start + 1, 1)
  else if detector == "auth_header" && !is_json do
    trim_right(source, line_value_end(source, start, outer_quote), start)
  else
    run(source, start, bare_value)
  end
  if stop == start do
    None
  else
    Some(ContextMatch {
      start: start,
      stop: stop,
      resume: stop,
      detector: detector,
      quote: is_json
    })
  end
end

fn after_key(source :: Input,
  stop :: Int,
  detector :: String,
  quoted_key :: Bool,
  outer_quote :: Int) -> Option<ContextMatch> do
  if detector == "" do
    return None
  end
  let separator = run(source, stop, horizontal)
  let c = byte(source, separator)
  if c != 58 && c != 61 do
    return None
  end
  let is_json = quoted_key && c == 58
  let start = if is_json do
    run(source, separator + 1, space)
  else
    run(source, separator + 1, horizontal)
  end
  assignment_value(source, start, detector, is_json, outer_quote)
end

pub fn assignment(source :: Input, at :: Int, outer_quote :: Int) -> Option<ContextMatch> do
  let c = byte(source, at)
  if c == 34 && outer_quote == 0 do
    let closing = read_key(source, at + 1, at + 1)
    if closing < 0 do
      return None
    end
    case json_key(source, closing, at) do
      Ok(key) -> after_key(source, closing + 1, key_detector(key), true, outer_quote)
      Err(_) -> None
    end
  else if key_initial(c) && !key_char(byte(source, at - 1)) do
    let stop = plain_key_end(source, at, at + 14)
    case text(source, at, stop) do
      Ok(key) -> after_key(source, stop, key_detector(key), false, outer_quote)
      Err(_) -> None
    end
  else
    None
  end
end

fn scheme_char(c :: Int) -> Bool do
  alnum(c) || c == 43 || c == 45 || c == 46
end

fn authority_char(c :: Int) -> Bool do
  c >= 0
    && !space(c)
    && c != 47
    && c != 63
    && c != 35
    && c != 34
    && c != 39
    && c != 60
    && c != 62
    && c != 92
end

fn last_userinfo(source :: Input, at :: Int, found :: Int) -> Int do
  let c = byte(source, at)
  if !authority_char(c) do
    found
  else if c == 64 do
    last_userinfo(source, at + 1, at)
  else
    last_userinfo(source, at + 1, found)
  end
end

pub fn url_credentials(source :: Input, at :: Int) -> Option<ContextMatch> do
  if !alpha(byte(source, at)) || scheme_char(byte(source, at - 1)) do
    return None
  end
  let separator = run(source, at + 1, scheme_char)
  if byte(source, separator) != 58
    || byte(source, separator + 1) != 47
    || byte(source, separator + 2) != 47 do
    return None
  end
  let start = separator + 3
  let stop = last_userinfo(source, start, -1)
  if stop <= start || !authority_char(byte(source, stop + 1)) do
    None
  else
    Some(ContextMatch {
      start: start,
      stop: stop,
      resume: stop + 1,
      detector: "url_credentials",
      quote: false
    })
  end
end
