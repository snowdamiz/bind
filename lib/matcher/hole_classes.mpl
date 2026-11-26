from MatchTokens import TextBody, after_token_at, byte_at, slice_text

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

fn ipv4(text :: String) -> Bool do
  Regex.is_match(~r/\A(?:(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\z/,
    text)
end

fn ipv6_groups(text :: String, allow_ipv4_tail :: Bool) -> Int!String do
  if text == "" do
    return Ok(0)
  end
  let parts = String.split(text, ":")
  let last = List.length(parts) - 1
  let dotted_tail = allow_ipv4_tail && ipv4(List.get(parts, last))
  let hex_count = if dotted_tail do
    last
  else
    last + 1
  end
  let valid = List.all(List.take(parts, hex_count),
    fn part -> Regex.is_match(~r/\A[0-9a-fA-F]{1,4}\z/, part) end)
  if !valid do
    Err("invalid IPv6 group")
  else if dotted_tail do
    Ok(hex_count + 2)
  else
    Ok(hex_count)
  end
end

fn ipv6(text :: String) -> Bool!String do
  let sides = String.split(text, "::")
  case List.length(sides) do
    1 ->
      let groups = ipv6_groups(text, true)?
      Ok(groups == 8)
    2 ->
      let left = ipv6_groups(List.get(sides, 0), false)?
      let right = ipv6_groups(List.get(sides, 1), true)?
      Ok(left + right < 8)
    _ -> Ok(false)
  end
end

fn ip(text :: String) -> Bool do
  if String.contains(text, ":") do
    case ipv6(text) do
      Ok(valid) -> valid
      Err(_) -> false
    end
  else
    ipv4(text)
  end
end

fn iso_time(text :: String) -> Bool do
  Regex.is_match(~r/\A[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])(?:[Tt ](?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:[Zz]|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9])?)?\z/,
    text)
end

fn apache_time(text :: String) -> Bool do
  let bare = if String.starts_with(text, "[") && String.ends_with(text, "]") do
    String.slice(text, 1, String.length(text) - 1)
  else
    text
  end
  Regex.is_match(~r/\A(?:0[1-9]|[12][0-9]|3[01])\/(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\/[0-9]{4}:(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9][ \t]+[+-](?:[01][0-9]|2[0-3])[0-5][0-9]\z/,
    bare)
end

fn syslog_time(text :: String) -> Bool do
  Regex.is_match(~r/\A(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[ \t]+(?:[1-9]|0[1-9]|[12][0-9]|3[01])[ \t]+(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]\z/,
    text)
end

fn time_ends(body :: TextBody, index :: Int) -> List<Int> do
  let first = List.get(body.tokens, index)
  for next in (index + 1)..(index + 4) when next <= body.count do
    let stop = List.get(body.tokens, next - 1).stop
    let text = slice_text(body.raw, first.start, stop)
    case next - index do
      1 -> if iso_time(text) do
        [next]
      else
        []
      end
      2 -> if iso_time(text) || apache_time(text) do
        [next]
      else
        []
      end
      _ -> if syslog_time(text) do
        [next]
      else
        []
      end
    end
  end
    |> List.flatten()
end

fn quoted_stop(body :: TextBody, index :: Int, quote :: Int) -> Int do
  if index >= body.size do
    return -1
  end
  let byte = byte_at(body, index)
  case byte do
    92 -> quoted_stop(body, index + 2, quote)
    _ when byte == quote -> index + 1
    _ -> quoted_stop(body, index + 1, quote)
  end
end

fn json_stop(body :: TextBody, index :: Int, depth :: Int) -> Int do
  if depth == 0 do
    return index
  end
  if index < 0 || index >= body.size || depth > 128 do
    return -1
  end
  case byte_at(body, index) do
    34 -> json_stop(body, quoted_stop(body, index + 1, 34), depth)
    91 -> json_stop(body, index + 1, depth + 1)
    123 -> json_stop(body, index + 1, depth + 1)
    93 -> json_stop(body, index + 1, depth - 1)
    125 -> json_stop(body, index + 1, depth - 1)
    _ -> json_stop(body, index + 1, depth)
  end
end

fn structured_ends(class :: HoleClass, body :: TextBody, index :: Int) -> List<Int> do
  let start = List.get(body.tokens, index).start
  let first = byte_at(body, start)
  let stop = case class do
    Quoted when first == 34 || first == 39 -> quoted_stop(body, start + 1, first)
    JsonValue when first == 91 || first == 123 -> json_stop(body, start + 1, 1)
    _ -> -1
  end
  if stop < 0 do
    return []
  end
  case after_token_at(body, stop, index, body.count) do
    Some(next) ->
      if class == JsonValue do
        case Json.parse(slice_text(body.raw, start, stop)) do
          Ok(_) -> [next]
          Err(_) -> []
        end
      else
        [next]
      end
    None -> []
  end
end

fn redaction_token(text :: String) -> Bool do
  Regex.is_match(~r/\A<(?:card|us_ssn|email|phone|ip|long_digits|name|address|free_text|secret:[a-z][a-z0-9_]*|(?:email|phone):[0-9a-f]{16})>\z/,
    text)
end

fn single_token(class :: HoleClass, text :: String) -> Bool do
  case class do
    Uuid -> Regex.is_match(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i,
      text)
    Ip -> ip(text)
    Integer ->
      case String.to_int(text) do
        Some(_) -> true
        None -> false
      end
    Decimal ->
      case String.to_float(text) do
        Some(value) -> value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308
        None -> false
      end
    Hex -> Regex.is_match(~r/\A(?:0x)?[0-9a-f]+\z/i, text)
    Word -> true
    _ -> false
  end
end

pub fn typed_ends(class :: HoleClass, body :: TextBody, index :: Int) -> List<Int> do
  let token = List.get(body.tokens, index)
  if String.starts_with(token.text, "<") && redaction_token(token.text) do
    return [index + 1]
  end
  case class do
    Time -> time_ends(body, index)
    Quoted -> structured_ends(class, body, index)
    JsonValue -> structured_ends(class, body, index)
    _ -> if single_token(class, token.text) do
      [index + 1]
    else
      []
    end
  end
end
