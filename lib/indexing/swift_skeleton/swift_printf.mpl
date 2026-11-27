pub struct Conversion do
  code :: String
  privacy :: Option<String>
  argument_index :: Option<Int>
end

pub type FormatPiece do
  FormatText(String)
  FormatHole(Conversion)
end

fn conversion(token :: String, os_log :: Bool, pattern :: Regex) -> FormatPiece!String do
  if token == "%%" do
    return Ok(FormatText("%"))
  end
  let fields = Option.ok_or(Regex.captures(pattern, token), "unsupported Swift format conversion")?
  let code = List.get(fields, 4)
  if code == "" do
    return Err("unsupported Swift format conversion")
  end
  let annotation = List.get(fields, 2)
  if annotation != "" && !os_log do
    return Err("unexpected privacy in Swift format")
  end
  let position = List.get(fields, 3)
  let index = if position == "" do
    None
  else
    let number = Option.ok_or(String.to_int(position), "invalid Swift format position")?
    Some(number - 1)
  end
  let privacy = if annotation == "" do
    None
  else
    Some("." <> annotation)
  end
  Ok(FormatHole(Conversion {
    code: String.to_lower(code),
    privacy: privacy,
    argument_index: index
  }))
end

pub fn format_pieces(text :: String, os_log :: Bool) -> List<FormatPiece>!String do
  if String.contains(text, "\0") do
    return Err("NUL in Swift format")
  end
  let pattern = ~r/(%%|%(?:\{(public|private)\})?(?:([1-9][0-9]*)\$)?[-+ #0']*[0-9]*(?:\.[0-9]*)?(?:hh|ll|[hlqLztj])?([dDiUuXxfFeEgG@s])|%)/
  let marked = Regex.replace(pattern, text, "\0\${1}\0")
  let pieces = for (index, token) in List.enumerate(String.split(marked, "\0")) do
    if index % 2 == 0 do
      FormatText(token)
    else
      conversion(token, os_log, pattern)?
    end
  end
  Ok(pieces)
end
