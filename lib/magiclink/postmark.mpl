from EmailTemplate import EmailContent

pub struct Postmark do
  endpoint :: String
  server_token :: String
  sender :: String
end

pub fn send_email(provider :: Postmark,
  recipient :: String,
  email :: EmailContent) -> Result<Unit, String> do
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
    |> Http.header("X-Postmark-Server-Token", provider.server_token)
    |> Http.json(payload)
    |> Http.timeout(5000)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(16384)
  # Provider bodies can echo the recipient or message. Expose only a fixed error.
  case Http.send(request) do
    Ok(response) ->
      if response.status != 200 do
        return Err("email provider rejected the message")
      end
      case provider_error_code(response.body) do
        Ok(0) -> Ok(())
        _ -> Err("email provider rejected the message")
      end
    Err(_) -> Err("email provider request failed")
  end
end

fn provider_error_code(body :: String) -> Result<Int, String> do
  let result = Json.parse(body)?
  Json.as_int(Json.object_get(result, "ErrorCode")?)
end
