from Bindings.Rs256 import sign_jwt, verify_jwt

fn fixture(name :: String) -> Bytes do
  let directory = Env.get("RS256_TEST_FIXTURES", "")
  case File.read("#{directory}/#{name}") do
    Ok(value) -> Bytes.from_utf8(value)
    Err(error) -> panic("RS256 fixture #{name}: #{error}")
  end
end

fn require_bytes(result :: Bytes!String) -> Bytes do
  case result do
    Ok(bytes) -> bytes
    Err(message) -> panic(message)
  end
end

fn require_error(result :: Bytes!String) -> String do
  case result do
    Ok(_) -> panic("expected RS256 failure")
    Err(message) -> message
  end
end

test("RS256 links and round-trips PKCS#8 and SPKI with exact claims bytes") do
  let claims = fixture("claims.json")
  let token = require_bytes(sign_jwt(fixture("private.pem"), claims))
  let decoded = require_bytes(verify_jwt(fixture("public.pem"), token))
  assert_eq(Bytes.to_hex(decoded), Bytes.to_hex(claims))
end

test("RS256 accepts PKCS#1 private and public PEM") do
  let claims = fixture("claims.json")
  let token = require_bytes(sign_jwt(fixture("private-pkcs1.pem"), claims))
  let decoded = require_bytes(verify_jwt(fixture("public-pkcs1.pem"), token))
  assert_eq(Bytes.to_hex(decoded), Bytes.to_hex(claims))
end

test("RS256 verifies the OpenSSL token and rejects a different key") do
  let token = fixture("openssl.jwt")
  let decoded = require_bytes(verify_jwt(fixture("public.pem"), token))
  assert_eq(Bytes.to_hex(decoded), Bytes.to_hex(fixture("claims.json")))
  assert_eq(require_error(verify_jwt(fixture("wrong-public.pem"), token)), "RS256_INVALID_SIGNATURE")
end

test("RS256 rejects a correctly signed token with a different algorithm header") do
  let result = verify_jwt(fixture("public.pem"), fixture("wrong-algorithm.jwt"))
  assert_eq(require_error(result), "RS256_INVALID_TOKEN")
end

test("RS256 returns stable errors for invalid PEM, JSON and compact serialization") do
  let public_key = fixture("public.pem")
  assert_eq(require_error(sign_jwt(fixture("private.pem"), Bytes.from_utf8("[]"))), "RS256_INVALID_CLAIMS")
  assert_eq(require_error(sign_jwt(public_key, fixture("claims.json"))), "RS256_INVALID_KEY")
  assert_eq(require_error(verify_jwt(public_key, Bytes.from_utf8("bad.token"))), "RS256_INVALID_TOKEN")
end
