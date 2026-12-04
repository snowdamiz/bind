from EmailTemplate import EmailContent
from MagicLinkPolicy import delivery_accepted

pub struct Postmark do
  endpoint :: String
  token_file :: String
  sender :: String
end

pub fn validate_postmark_token(path :: String) -> String!String do
  let token = case File.read(path) do
    Ok(contents) -> String.trim(contents)
    Err(_) -> return Err("email provider credential unavailable")
  end
  if token == "" || String.length(token) > 1024 do
    return Err("invalid email provider credential")
  end
  Ok(token)
end

pub fn send_email(provider :: Postmark, recipient :: String, email :: EmailContent) -> Unit!String do
  let token = validate_postmark_token(provider.token_file)?
  let payload = json {
    From: provider.sender,
    To: recipient,
    Subject: email.subject,
    TextBody: email.body,
    TrackLinks: "None",
    TrackOpens: false
  }
  let request = Http.build(:post, provider.endpoint)
    |> Http.header("Accept", "application/json")
    |> Http.header("X-Postmark-Server-Token", token)
    |> Http.json(payload)
    |> Http.timeout(5000)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(16384)
  case Http.send(request) do
    Ok(response) ->
      case provider_error_code(response.body) do
        Ok(code) when delivery_accepted(response.status, code) -> Ok(())
        _ -> Err("email provider rejected the message")
      end
    Err(_) -> Err("email provider request failed")
  end
end

fn provider_error_code(body :: String) -> Int!String do
  let result = Json.parse(body)?
  Json.as_int(Json.object_get(result, "ErrorCode")?)
end
