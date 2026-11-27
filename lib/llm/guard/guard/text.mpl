from Redact import Policy, scan_scalar
from Redact.Lexer import Input, input, byte, starts, fixed, hex, run

pub fn denied_path(raw :: String) -> Bool do
  let path = String.to_lower(raw)
  if String.contains(path, "\\") || String.contains(path, "\0") do
    return true
  end
  let parts = String.split(path, "/")
  List.any(parts,
    fn part do part == ""
      || part == "."
      || part == ".."
      || part == "secrets"
      || String.starts_with(part, ".env")
      || String.ends_with(part, ".pem")
      || String.ends_with(part, ".key")
      || String.ends_with(part, ".tfvars")
      || String.ends_with(part, ".tfvars.json") end)
end

fn lowercase_hex(c :: Int) -> Bool do
  hex(c) && !(c >= 65 && c <= 70)
end

fn tag_end(source :: Input, at :: Int) -> Int do
  let (start, length) = if byte(source, at) == 126 do
    (at + 1, 64)
  else
    (at, 16)
  end
  let stop = start + length
  if byte(source, stop) == 62 && fixed(source, start, stop, lowercase_hex) do
    stop + 1
  else
    at - 7
  end
end

fn write_byte(output :: borrow BytesBuilder, value :: Int) -> Unit!String do
  Result.map_err(BytesBuilder.write_u8(output, value), fn _ -> "guard text byte" end)
end

fn write_mask(output :: borrow BytesBuilder, mask :: String) -> Unit!String do
  Result.map_err(BytesBuilder.write_bytes(output, Bytes.from_utf8(mask)),
    fn _ -> "guard text mask" end)
end

fn remove_tags(source :: Input, at :: Int, output :: borrow BytesBuilder) -> Unit!String do
  if at == source.size do
    return Ok(())
  end
  if byte(source, at) == 60 do
    let email = starts(source, at, "<email:")
    if email || starts(source, at, "<phone:") do
      let stop = tag_end(source, at + 7)
      if stop > at do
        write_mask(output,
          if email do
            "<email>"
          else
            "<phone>"
          end)?
        return remove_tags(source, stop, output)
      end
    end
  end
  write_byte(output, byte(source, at))?
  remove_tags(source, at + 1, output)
end

fn finish(output :: BytesBuilder, written :: Unit!String) -> String!String do
  let bytes = BytesBuilder.finish(output)
  written?
  Bytes.to_utf8(Result.map_err(bytes, fn _ -> "guard text output" end)?)
end

## Storage pseudonyms have project-level linkage. Model input uses class alone.
pub fn untag(raw :: String) -> String!String do
  if !String.contains(raw, "<email:") && !String.contains(raw, "<phone:") do
    return Ok(raw)
  end
  let source = input(raw)
  case BytesBuilder.new(source.size) do
    Ok(output) ->
      let written = remove_tags(source, 0, output)
      finish(output, written)
    Err(_) -> Err("guard text capacity")
  end
end

fn hex_value(source :: Input, at :: Int, stop :: Int, value :: Int) -> Int do
  if at == stop do
    return value
  end
  let c = byte(source, at)
  let digit = if c <= 57 do
    c - 48
  else if c <= 70 do
    c - 55
  else
    c - 87
  end
  hex_value(source, at + 1, stop, value * 16 + digit)
end

fn hex_escape(source :: Input, start :: Int, stop :: Int, resume :: Int) -> Option<(Int, Int)> do
  if start == stop || stop - start > 6 || stop > source.size || !fixed(source, start, stop, hex) do
    return None
  end
  let code = hex_value(source, start, stop, 0)
  Some((if code < 128 do
      code
    else
      32
    end,
    resume))
end

fn octal_escape(source :: Input, at :: Int, remaining :: Int, value :: Int) -> (Int, Int) do
  let c = byte(source, at)
  if remaining == 0 || c < 48 || c > 55 do
    return (if value < 128 do
        value
      else
        32
      end,
      at)
  end
  octal_escape(source, at + 1, remaining - 1, value * 8 + c - 48)
end

fn escape(source :: Input, at :: Int) -> Option<(Int, Int)> do
  let marker = run(source, at + 1, fn c -> c == 35 end)
  let start = marker + 1
  case byte(source, marker) do
    120 -> hex_escape(source, start, start + 2, start + 2)
    117 ->
      if byte(source, start) == 123 do
        let stop = run(source, start + 1, hex)
        if byte(source, stop) == 125 do
          hex_escape(source, start + 1, stop, stop + 1)
        else
          None
        end
      else
        hex_escape(source, start, start + 4, start + 4)
      end
    98 -> Some((8, start))
    102 -> Some((12, start))
    110 -> Some((10, start))
    114 -> Some((13, start))
    116 -> Some((9, start))
    118 -> Some((11, start))
    10 -> Some((-1, start))
    13 when byte(source, start) == 10 -> Some((-1, start + 1))
    13 -> Some((-1, start))
    c when c >= 48 && c <= 55 ->
      Some(octal_escape(source,
        start,
        if c <= 51 do
          2
        else
          1
        end,
        c - 48))
    -1 -> None
    _ when marker != at + 1 -> None
    c -> Some((c, start))
  end
end

fn project_escapes(source :: Input, at :: Int, output :: borrow BytesBuilder) -> Unit!String do
  if at == source.size do
    return Ok(())
  end
  let c = byte(source, at)
  let (value, next) = if c == 92 do
    Option.unwrap_or(escape(source, at), (c, at + 1))
  else
    (c, at + 1)
  end
  if value >= 0 do
    write_byte(output, value)?
  end
  project_escapes(source, next, output)
end

## Inspect decoded source escapes without rewriting unrelated source bytes.
pub fn escaped_secret_mask(raw :: String, policy :: Policy) -> Option<String>!String do
  if !String.contains(raw, "\\") do
    return Ok(None)
  end
  let source = input(raw)
  let projected = case BytesBuilder.new(source.size) do
    Ok(output) ->
      let written = project_escapes(source, 0, output)
      finish(output, written)?
    Err(_) -> return Err("guard text capacity")
  end
  if projected == raw do
    return Ok(None)
  end
  let decoded = untag(projected)?
  let hits = scan_scalar(decoded, "", false, policy)
  if List.length(hits) != 0 do
    return Ok(Some(String.replace(List.head(hits).replacement, "\"", "")))
  end
  if decoded != projected do
    return Ok(Some("<pseudonymous_id>"))
  end
  Ok(None)
end
