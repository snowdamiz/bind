pub struct AppClaims do
  iss :: String
  iat :: Int
  exp :: Int
end

fn signature_segment(signature :: Bytes) -> String do
  Bytes.to_base64(signature)
    |> String.replace("+", "-")
    |> String.replace("/", "_")
    |> String.replace("=", "")
end

fn decode_signature(segment :: String) -> Result<Bytes, String> do
  let signature = Bytes.from_base64(
    String.replace(String.replace(segment, "-", "+"), "_", "/"))?
  if signature_segment(signature) == segment do
    Ok(signature)
  else
    Err("noncanonical signature encoding")
  end
end

fn compact_parts(token :: String) -> Result<(String, String, String), String> do
  case String.split(token, ".") do
    [header, payload, signature] ->
      if header != "" && payload != "" && signature != "" do
        Ok((header, payload, signature))
      else
        Err("expected three nonempty compact segments")
      end
    _ -> Err("expected three nonempty compact segments")
  end
end

fn supported_header(text :: String) -> Bool do
  case Json.parse(text) do
    Err(_) -> false
    Ok(header) ->
      case (Json.object_get(header, "alg"), Json.object_get(header, "crit"), Json.object_get(header, "b64")) do
        (Ok(algorithm), Err(_), Err(_)) ->
          case Json.as_string(algorithm) do
            Ok(name) -> name == "RS256"
            Err(_) -> false
          end
        _ -> false
      end
  end
end

pub fn sign(claims :: AppClaims, key :: borrow SecretBytes) -> Result<String, CryptoError> do
  let protected = Base64.encode_url(Json.encode(json { alg: "RS256", typ: "JWT" }))
  let payload = Base64.encode_url(Json.encode(json { iss: claims.iss, iat: claims.iat, exp: claims.exp }))
  let input = protected <> "." <> payload
  let signature = Crypto.rs256_sign(key, Bytes.from_utf8(input))?
  Ok(input <> "." <> signature_segment(signature))
end

# Verifies the signature and returns the three typed claims. This does not
# authorize an issuer, check time against a clock, or acquire a credential.
pub fn verify_signature(token :: String, key :: Bytes) -> Result<AppClaims, String> do
  let (header, payload, signature) = compact_parts(token)?
  let header_text = Base64.decode_url(header)?
  if !supported_header(header_text) do
    return Err("unsupported JWT header")
  end
  let binary_signature = decode_signature(signature)?
  let input = Bytes.from_utf8(header <> "." <> payload)
  case Crypto.rs256_verify(key, input, binary_signature) do
    Ok(true) ->
      let payload_text = Base64.decode_url(payload)?
      let decoded = Json.parse(payload_text)?
      let iss = Json.as_string(Json.object_get(decoded, "iss")?)?
      let iat = Json.as_int(Json.object_get(decoded, "iat")?)?
      let exp = Json.as_int(Json.object_get(decoded, "exp")?)?
      Ok(AppClaims { iss: iss, iat: iat, exp: exp })
    _ -> Err("JWT signature verification failed")
  end
end
