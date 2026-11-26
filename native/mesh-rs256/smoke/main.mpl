from Bindings.Codec import gzip_encode, gzip_decode
from Bindings.Rs256 import sign_jwt, verify_jwt

fn read_fixture(directory :: String, name :: String) -> Bytes!String do
  let value = File.read("#{directory}/#{name}")?
  Ok(Bytes.from_utf8(value))
end

fn check_and_sign(directory :: String) -> String!String do
  let claims = read_fixture(directory, "claims.json")?
  let public_key = read_fixture(directory, "public.pem")?
  let external_token = read_fixture(directory, "openssl.jwt")?
  let verified = verify_jwt(public_key, external_token)?
  let compressed = gzip_encode(verified)?
  let decoded = gzip_decode(compressed, Bytes.length(claims))?
  if Bytes.to_hex(decoded) != Bytes.to_hex(claims) do
    return Err("OpenSSL claims changed during verification or codec round-trip")
  end

  let private_key = read_fixture(directory, "private.pem")?
  let signed = sign_jwt(private_key, claims)?
  Bytes.to_utf8(signed)
end

fn main() do
  case check_and_sign(Env.get("RS256_TEST_FIXTURES", "")) do
    Ok(token) -> println(token)
    Err(message) -> panic(message)
  end
end
