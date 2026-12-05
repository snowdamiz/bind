from AppJwt import AppClaims, sign, verify_signature

fn fixture_claims() -> AppClaims do
  AppClaims {
    iss: "synthetic-bind-fixture",
    iat: Env.get_int("BIND_JWT_FIXTURE_IAT", 0),
    exp: Env.get_int("BIND_JWT_FIXTURE_EXP", 0)
  }
end

test("RS256 compact JWT native and standard library interoperability") do
  let expected = fixture_claims()
  let public_key = case File.read(Env.get("BIND_JWT_FIXTURE_PUBLIC", "")) do
    Ok(pem) -> Bytes.from_utf8(pem)
    Err(_) -> panic("synthetic public fixture missing")
  end
  let private_key = case Env.get_secret_hex("BIND_JWT_FIXTURE_PRIVATE_HEX") do
    Ok(key) -> key
    Err(_) -> panic("synthetic private fixture missing")
  end
  let token = case sign(expected, private_key) do
    Ok(value) -> value
    Err(_) -> panic("native fixture signing failed")
  end
  Secret.destroy(private_key)

  let external = case File.read(Env.get("BIND_JWT_FIXTURE_REFERENCE", "")) do
    Ok(value) -> value
    Err(_) -> panic("synthetic standard library fixture missing")
  end
  for candidate in [token, external] do
    case verify_signature(candidate, public_key) do
      Ok(claims) ->
        assert_eq(claims.iss, expected.iss)
        assert_eq(claims.iat, expected.iat)
        assert_eq(claims.exp, expected.exp)
      Err(_) -> panic("ordinary fixture verification failed")
    end
  end
  assert_eq(File.write(Env.get("BIND_JWT_FIXTURE_OUTPUT", ""), token), Ok(()))
end
