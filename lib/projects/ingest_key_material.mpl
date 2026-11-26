pub struct IngestKeyMaterial do
  id :: String
  plaintext :: String
  digest :: String
end

fn digit(index :: Int) -> String do
  String.slice("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", index, index + 1)
end

fn secure_random(size :: Int) -> Bytes!String do
  case Crypto.random_bytes(size) do
    Ok(value) -> Ok(value)
    Err(_) -> Err("key_entropy_unavailable")
  end
end

fn random_id(prefix :: String) -> String!String do
  let random = secure_random(16)?
  let unbiased = List.filter(Bytes.to_list(random), fn byte -> byte < 248 end)
  let suffix = String.join(List.map(unbiased, fn byte -> digit(byte % 62) end), "")
  let candidate = prefix <> suffix
  if String.length(candidate) >= 8 do
    Ok(String.slice(candidate, 0, 8))
  else
    random_id(candidate)
  end
end

fn divide_by_62(bytes :: List<Int>, remainder :: Int, quotient :: List<Int>) -> (List<Int>, Int) do
  case bytes do
    [] -> (List.reverse(quotient), remainder)
    byte :: rest ->
      let value = remainder * 256 + byte
      divide_by_62(rest, value % 62, [value / 62] ++ quotient)
  end
end

fn encode_secret(bytes :: List<Int>, remaining :: Int, suffix :: String) -> String do
  if remaining == 0 do
    return suffix
  end
  let (quotient, remainder) = divide_by_62(bytes, 0, [])
  encode_secret(quotient, remaining - 1, digit(remainder) <> suffix)
end

pub fn mint_ingest_key(key_type :: String) -> IngestKeyMaterial!String do
  let prefix = if key_type == "public" do "bpk_" else "bsk_" end
  let id = random_id("")?
  let bytes = secure_random(32)?
  # Forty-three base62 digits cover the full 256-bit range, including leading zeroes.
  let secret = encode_secret(Bytes.to_list(bytes), 43, "")
  let plaintext = prefix <> id <> "_" <> secret
  Ok(IngestKeyMaterial {
    id: id,
    plaintext: plaintext,
    digest: Crypto.sha256_hex(Bytes.from_utf8(plaintext))
  })
end
