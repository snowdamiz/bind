from SwiftFacts import (
  SwiftSyntax,
  SourceSpan,
  SwiftArgument,
  json_items,
  decode_span,
  decode_arguments
)

pub struct Interpolation do
  span :: SourceSpan
  source :: String
  arguments :: List<SwiftArgument>
end

pub type LiteralPiece do
  Text(String)
  Embedded(Interpolation)
end

struct SwiftLiteralLayout do
  first :: Int
  last :: Int
  indent :: Option<String>
  escapes :: Regex
end

fn slice(raw :: Bytes, first :: Int, end_byte :: Int) -> String!String do
  Bytes.to_utf8(Bytes.slice(raw, first, end_byte - first)?)
end

fn layout(value :: SwiftSyntax, raw :: Bytes) -> SwiftLiteralLayout!String do
  let opening = Option.ok_or(Regex.captures(~r/\A([#]*)(\x22{3}|\x22)/, value.text),
    "invalid Swift string delimiter")?
  let hashes = List.get(opening, 1)
  let quotes = List.get(opening, 2)
  let opening_size = String.length(List.get(opening, 0))
  let closing = quotes <> hashes
  let close = Bytes.length(raw) - String.length(closing)
  if close < opening_size || !String.ends_with(value.text, closing) do
    return Err("invalid Swift string delimiter")
  end
  let escapes = Regex.compile("(\\\\"
    <> hashes
    <> "(?:u\\{[0-9a-fA-F]{1,8}\\}|[ \\t]*\\n|[\\s\\S])?)")?
  if quotes == "\"" do
    return Ok(SwiftLiteralLayout {
      first: opening_size,
      last: close,
      indent: None,
      escapes: escapes
    })
  end
  let body = slice(raw, opening_size, close)?
  let leading = Option.ok_or(Regex.captures(~r/\A(?:\r\n|\n|\r)/, body),
    "missing Swift opening newline")?
  let trailing = Option.ok_or(Regex.captures(~r/(\r\n|\n|\r)([ \t]*)\z/, body),
    "missing Swift closing newline")?
  let first = opening_size + String.length(List.get(leading, 0))
  let last = close - String.length(List.get(trailing, 0))
  Ok(SwiftLiteralLayout {
    first: first,
    last: (if first > last do
      first
    else
      last
    end),
    indent: Some(List.get(trailing, 2)),
    escapes: escapes
  })
end

fn dedent(text :: String,
  indent :: String,
  at_line_start :: Bool,
  ends_at_hole :: Bool) -> String!String do
  let lines = String.split(text, "\n")
  let count = List.length(lines)
  let result = for (index, line) in List.enumerate(lines) do
    if index == 0 && !at_line_start do
      line
    else if String.starts_with(line, indent) do
      String.slice(line, String.length(indent), String.length(line))
    else if String.starts_with(indent, line) && (index + 1 < count || !ends_at_hole) do
      ""
    else
      return Err("invalid Swift multiline string indentation")
    end
  end
  Ok(String.join(result, "\n"))
end

fn unicode_escape(hex :: String) -> String!String do
  let digits = Bytes.to_list(Bytes.from_utf8(String.to_lower(hex)))
  let scalar = List.reduce(digits,
    0,
    fn value, digit do
      let nibble = if digit <= 57 do
        digit - 48
      else
        digit - 87
      end
      value * 16 + nibble
    end)
  let bytes = if scalar < 128 do
    [scalar]
  else if scalar < 2048 do
    [192 + scalar / 64, 128 + scalar % 64]
  else if scalar < 65536 do
    [224 + scalar / 4096, 128 + scalar / 64 % 64, 128 + scalar % 64]
  else if scalar <= 1114111 do
    [240 + scalar / 262144, 128 + scalar / 4096 % 64, 128 + scalar / 64 % 64, 128 + scalar % 64]
  else
    return Err("invalid Swift Unicode scalar")
  end
  Bytes.to_utf8(Result.map_err(Bytes.from_list(bytes), fn _ -> "invalid Swift Unicode escape" end)?)
end

fn decode_escape(token :: String, multiline :: Bool) -> String!String do
  let tail = Regex.replace(~r/\A\\#*/, token, "")
  case tail do
    "0" -> Ok("\0")
    "\\" -> Ok("\\")
    "t" -> Ok("\t")
    "n" -> Ok("\n")
    "r" -> Ok("\r")
    "\"" -> Ok("\"")
    "'" -> Ok("'")
    _ ->
      if multiline && Regex.is_match(~r/\A[ \t]*\n\z/, tail) do
        Ok("")
      else
        case Regex.captures(~r/\Au\{([0-9a-fA-F]{1,8})\}\z/, tail) do
          Some(parts) -> unicode_escape(List.get(parts, 1))
          None -> Err("invalid Swift string escape")
        end
      end
  end
end

fn cook(raw :: Bytes,
  bounds :: SwiftLiteralLayout,
  start :: Int,
  stop :: Int,
  ends_at_hole :: Bool) -> String!String do
  let text = slice(raw, start, stop)?
  let dedented = case bounds.indent do
    None -> text
    Some(indent) ->
      let previous = Bytes.get(raw, start - 1)?
      let normalized = String.replace(String.replace(text, "\r\n", "\n"), "\r", "\n")
      dedent(normalized, indent, previous == 10 || previous == 13, ends_at_hole)?
  end
  if String.contains(dedented, "\0") do
    return Err("unexpected NUL in Swift source")
  end
  let marked = Regex.replace(bounds.escapes, dedented, "\0\${1}\0")
  let chunks = for (index, token) in List.enumerate(String.split(marked, "\0")) do
    if index % 2 == 0 do
      token
    else
      decode_escape(token, Option.is_some(bounds.indent))?
    end
  end
  Ok(String.join(chunks, ""))
end

pub fn literal_pieces(value :: SwiftSyntax) -> List<LiteralPiece>!String do
  let shape = Option.ok_or(value.swift, "Swift literal syntax is absent")?
  if Json.as_string(Json.object_get(shape, "shape")?)? != "string" do
    return Err("expected Swift literal syntax")
  end
  let raw = Bytes.from_utf8(value.text)
  let bounds = layout(value, raw)?
  let interpolations = for item in json_items(Json.object_get(shape, "interpolations")?)? do
    let span = decode_span(value.span.file, Json.object_get(item, "span")?)?
    let arguments = decode_arguments(value.span.file, Json.object_get(item, "arguments")?)?
    let source = slice(raw,
      span.start_byte - value.span.start_byte,
      span.end_byte - value.span.start_byte)?
    Interpolation { span: span, source: source, arguments: arguments }
  end
  let pieces = for (index, hole) in List.enumerate(interpolations) do
    let start = hole.span.start_byte - value.span.start_byte
    let stop = hole.span.end_byte - value.span.start_byte
    let cursor = if index == 0 do
      bounds.first
    else
      List.get(interpolations, index - 1).span.end_byte - value.span.start_byte
    end
    if start < cursor || stop > bounds.last do
      return Err("invalid FileFacts interpolation span")
    end
    [Text(cook(raw, bounds, cursor, start, true)?), Embedded(hole)]
  end
  let count = List.length(interpolations)
  let last = if count == 0 do
    bounds.first
  else
    List.get(interpolations, count - 1).span.end_byte - value.span.start_byte
  end
  Ok(List.flatten(pieces) ++ [Text(cook(raw, bounds, last, bounds.last, false)?)])
end

pub fn static_string(value :: SwiftSyntax) -> String!String do
  case literal_pieces(value)? do
    [Text(text)] -> Ok(text)
    _ -> Err("expected a static Swift string literal")
  end
end
