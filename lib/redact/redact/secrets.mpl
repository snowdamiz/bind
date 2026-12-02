from Redact.Lexer import (
  Input,
  input,
  byte,
  text,
  starts,
  starts_bytes,
  run,
  alnum,
  word
)

fn pem_label_end(source :: Input, at :: Int, limit :: Int) -> Int do
  let c = byte(source, at)
  if c == 45 && starts(source, at, "-----") do
    at
  else if at >= limit || !(alnum(c) || c == 32 || c == 45) do
    -1
  else
    pem_label_end(source, at + 1, limit)
  end
end

fn pem_end(source :: Input, at :: Int, closing :: Input) -> Int do
  if at >= source.size do
    source.size
  else if byte(source, at) == 45 && starts_bytes(source, at, closing) do
    at + closing.size
  else
    pem_end(source, at + 1, closing)
  end
end

pub fn private_key(source :: Input, at :: Int) -> Int do
  if byte(source, at) != 45 || byte(source, at + 5) != 66 || !starts(source, at, "-----BEGIN ") do
    return at
  end
  let start = at + 11
  let stop = pem_label_end(source, start, start + 64)
  if stop < 0 do
    return at
  end
  case text(source, start, stop) do
    Ok(label) ->
      if label == "PRIVATE KEY"
        || String.ends_with(label, " PRIVATE KEY")
        || label == "PGP PRIVATE KEY BLOCK" do
        let closing = input("-----END " <> label <> "-----")
        pem_end(source, stop + 5, closing)
      else
        at
      end
    Err(_) -> at
  end
end

fn base64url(c :: Int) -> Bool do
  word(c) || c == 45
end

fn json_header(source :: Input, start :: Int, stop :: Int) -> Bool!String do
  let header = text(source, start, stop)?
  let raw = Bytes.from_base64(String.replace(String.replace(header, "-", "+"), "_", "/"))?
  let decoded = Bytes.to_utf8(raw)?
  if !String.starts_with(String.trim_start(decoded), "{") do
    return Ok(false)
  end
  let _ = Json.parse(decoded)?
  Ok(true)
end

pub fn jwt(source :: Input, at :: Int) -> Int do
  if !base64url(byte(source, at)) || base64url(byte(source, at - 1)) do
    return at
  end
  let first = run(source, at + 1, base64url)
  if byte(source, first) != 46 do
    return at
  end
  let second = run(source, first + 1, base64url)
  if second == first + 1 || byte(source, second) != 46 do
    return at
  end
  let third = run(source, second + 1, base64url)
  if third == second + 1 do
    return at
  end
  case json_header(source, at, first) do
    Ok(true) -> third
    _ -> at
  end
end

pub fn token_prefixes(extra :: List<String>) -> List<Input> do
  let prefixes = [
    "ghp_",
    "github_pat_",
    "gho_",
    "ghu_",
    "ghs_",
    "ghr_",
    "bpk_",
    "bsk_",
    "bpat_",
    "bprj_"
  ]
  for prefix in List.concat(prefixes, extra) do
    input(prefix)
  end
end

fn vendor_end(source :: Input, at :: Int, prefixes :: List<Input>, index :: Int) -> Int do
  if index == List.length(prefixes) do
    return at
  end
  let prefix = List.get(prefixes, index)
  if prefix.size > 0 && starts_bytes(source, at, prefix) do
    let start = at + prefix.size
    if alnum(byte(source, start)) do
      return run(source, start + 1, word)
    end
  end
  vendor_end(source, at, prefixes, index + 1)
end

pub fn vendor_token(source :: Input, at :: Int, prefixes :: List<Input>) -> Int do
  if !alnum(byte(source, at)) || word(byte(source, at - 1)) do
    return at
  end
  vendor_end(source, at, prefixes, 0)
end
