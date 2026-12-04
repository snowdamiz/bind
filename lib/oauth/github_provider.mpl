from OauthForm import encode_component
from OauthPolicy import primary_email_allowed, subject_allowed

pub struct GithubOAuth do
  app_origin :: String
  callback_url :: String
  client_id :: String
  client_secret_file :: String
  authorize_url :: String
  token_url :: String
  api_url :: String
end

pub struct VerifiedGithubIdentity do
  subject :: String
  email :: String
  display_name :: String
end

fn callback_path() -> String do
  "/v1/auth/github/callback"
end

pub fn github_oauth_from_environment(app_origin :: String,
  api_origin :: String) -> GithubOAuth!String do
  let client_id = Env.get("BIND_GITHUB_OAUTH_CLIENT_ID", "")
  let https_origin = ~r/^https:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?$/
  if !Regex.is_match(https_origin, app_origin)
    || !Regex.is_match(https_origin, api_origin)
    || !Regex.is_match(~r/^[A-Za-z0-9_-]{1,128}$/, client_id) do
    return Err("invalid GitHub OAuth configuration")
  end
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  let default_secret_file = if directory == "" do
    ""
  else
    "#{directory}/github_oauth_client_secret"
  end
  let client_secret_file = Env.get("BIND_GITHUB_OAUTH_CLIENT_SECRET_FILE", default_secret_file)
  let _ = read_client_secret(client_secret_file)?
  Ok(GithubOAuth {
    app_origin: app_origin,
    callback_url: api_origin <> callback_path(),
    client_id: client_id,
    client_secret_file: client_secret_file,
    authorize_url: "https://github.com/login/oauth/authorize",
    token_url: "https://github.com/login/oauth/access_token",
    api_url: "https://api.github.com"
  })
end

fn read_client_secret(path :: String) -> String!String do
  case File.read(path) do
    Ok(contents) ->
      let secret = String.trim(contents)
      if secret == "" || String.length(secret) > 1024 do
        Err("invalid GitHub OAuth credential")
      else
        Ok(secret)
      end
    Err(_) -> Err("GitHub OAuth credential is unavailable")
  end
end

pub fn authorization_url(config :: GithubOAuth, state :: String, verifier :: String) -> String do
  let digest = Bytes.to_base64(Crypto.sha256(Bytes.from_utf8(verifier)))
  let challenge = String.replace(String.replace(String.replace(digest, "+", "-"), "/", "_"),
    "=",
    "")
  "#{config.authorize_url}?client_id=#{encode_component(config.client_id)}"
    <> "&redirect_uri=#{encode_component(config.callback_url)}&scope=user%3Aemail"
    <> "&state=#{state}&code_challenge=#{challenge}&code_challenge_method=S256"
end

fn send_json(request :: Int, limit :: Int, timeout_ms :: Int) -> Json!String do
  let response = request
    |> Http.timeout(timeout_ms)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(limit)
    |> Http.send()?
  if response.status != 200 do
    return Err("GitHub rejected the OAuth request")
  end
  Json.parse(response.body)
end

fn string_field(object :: Json, field :: String) -> String!String do
  Json.as_string(Json.object_get(object, field)?)
end

fn exchange_code(config :: GithubOAuth, code :: String, verifier :: String) -> String!String do
  let secret = read_client_secret(config.client_secret_file)?
  let body = "client_id=#{encode_component(config.client_id)}&client_secret=#{encode_component(secret)}"
    <> "&code=#{encode_component(code)}&redirect_uri=#{encode_component(config.callback_url)}"
    <> "&code_verifier=#{encode_component(verifier)}"
  let request = Http.build(:post, config.token_url)
    |> Http.header("Accept", "application/json")
    |> Http.header("Content-Type", "application/x-www-form-urlencoded")
    |> Http.body(body)
  let response = send_json(request, 16384, 5000)?
  let token = string_field(response, "access_token")?
  let token_type = string_field(response, "token_type")?
  let scope = string_field(response, "scope")?
  if String.to_lower(token_type) != "bearer"
    || scope != "user:email"
    || !Regex.is_match(~r/^[A-Za-z0-9._~+\/-]{1,1024}=*$/, token) do
    return Err("invalid GitHub OAuth token")
  end
  Ok(token)
end

fn github_get(config :: GithubOAuth,
  path :: String,
  token :: String,
  timeout_ms :: Int) -> Json!String do
  let request = Http.build(:get, config.api_url <> path)
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("Authorization", "Bearer #{token}")
    |> Http.header("User-Agent", "Bind")
    |> Http.header("X-GitHub-Api-Version", "2022-11-28")
  send_json(request, 65536, timeout_ms)
end

type PrimaryEmail do
  MissingPrimary
  RejectedPrimary
  VerifiedPrimary(String)
end

fn primary_email(emails :: Json,
  index :: Int,
  length :: Int,
  primary :: PrimaryEmail) -> PrimaryEmail!String do
  if index >= length do
    return Ok(primary)
  end
  let item = Json.array_get(emails, index)?
  let is_primary = Json.as_bool(Json.object_get(item, "primary")?)?
  if !is_primary do
    return primary_email(emails, index + 1, length, primary)
  end
  let verified = Json.as_bool(Json.object_get(item, "verified")?)?
  let email = string_field(item, "email")?
  let mailbox = ~r/^[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9.-]+$/
  if !primary_email_allowed(verified, primary == MissingPrimary, String.length(email), Regex.is_match(mailbox, email)) do
    return Ok(RejectedPrimary)
  end
  primary_email(emails, index + 1, length, VerifiedPrimary(email))
end

fn read_primary_email(config :: GithubOAuth,
  token :: String,
  page :: Int,
  deadline :: Int) -> Option<String>!String do
  let timeout_ms = (deadline - Monotonic.now_nanos()) / 1_000_000
  if timeout_ms <= 0 do
    return Err("GitHub email lookup timed out")
  end
  let emails = github_get(config, "/user/emails?per_page=100&page=#{page}", token, timeout_ms)?
  let length = Json.array_length(emails)?
  case primary_email(emails, 0, length, MissingPrimary)? do
    VerifiedPrimary(email) -> Ok(Some(email))
    RejectedPrimary -> Ok(None)
    MissingPrimary when length == 100 -> read_primary_email(config, token, page + 1, deadline)
    MissingPrimary -> Ok(None)
  end
end

pub fn fetch_github_identity(config :: GithubOAuth,
  code :: String,
  verifier :: String) -> Option<VerifiedGithubIdentity>!String do
  let token = exchange_code(config, code, verifier)?
  let email = read_primary_email(config, token, 1, Monotonic.now_nanos() + 5_000_000_000)?
  case email do
    None -> Ok(None)
    Some(address) ->
      let profile = github_get(config, "/user", token, 5000)?
      let subject = Json.as_int(Json.object_get(profile, "id")?)?
      if !subject_allowed(subject) do
        return Err("invalid GitHub account ID")
      end
      let display_name = case string_field(profile, "name") do
        Ok(name) -> name
        Err(_) -> string_field(profile, "login")?
      end
      Ok(Some(VerifiedGithubIdentity {
        subject: "#{subject}",
        email: address,
        display_name: display_name
      }))
  end
end
