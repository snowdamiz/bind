from Bindings.Rs256 import sign_jwt
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub struct InstallationRepository do
  installation_id :: Int
  repository_id :: Int
end

pub type RepositoryRead do
  Contents
  PullRequests
  Deployments
  Metadata
end

# Bind this callback to the current attempt's project and its current app mapping.
pub type AuthorizeRepository = Fun(String, InstallationRepository) -> Bool!String

fn read_permission_name(permission :: RepositoryRead) -> String do
  case permission do
    Contents -> "contents"
    PullRequests -> "pull_requests"
    Deployments -> "deployments"
    Metadata -> "metadata"
  end
end

fn valid_origin(origin :: String) -> Bool do
  origin == "https://api.github.com"
    || Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin)
end

fn signed_app_jwt(client_id :: String, private_key_pem :: Bytes) -> String!String do
  let now = DateTime.to_unix_secs(DateTime.utc_now())
  let claims = json { iss: client_id, iat: now - 60, exp: now + 540 }
  let token = Result.map_err(sign_jwt(private_key_pem, Bytes.from_utf8(Json.encode(claims))),
    fn _ -> "GitHub App JWT signing failed" end)?
  Result.map_err(Bytes.to_utf8(token), fn _ -> "GitHub App JWT signing failed" end)
end

fn field(value :: JsonValue, key :: String) -> JsonValue!String do
  case value do
    JsonObject(members) ->
      case List.filter(members, fn member -> Tuple.first(member) == key end) do
        [(_, member)] -> Ok(member)
        _ -> Err("invalid GitHub installation token response")
      end
    _ -> Err("invalid GitHub installation token response")
  end
end

fn valid_permission(member :: (String, JsonValue),
  requested :: List<String>,
  keys :: List<String>) -> Bool do
  let (name, level) = member
  level == JsonString("read")
    && (name == "metadata" || List.contains(requested, name))
    && List.length(List.filter(keys, fn key -> key == name end)) == 1
end

fn granted_read_permissions(value :: JsonValue, requested :: List<String>) -> Bool do
  case value do
    JsonObject(members) ->
      let keys = List.map(members, fn member -> Tuple.first(member) end)
      List.all(requested, fn name -> List.contains(keys, name) end)
        && List.all(members, fn member -> valid_permission(member, requested, keys) end)
    _ -> false
  end
end

fn parse_token(body :: String,
  repository_id :: Int,
  requested :: List<String>) -> (String, Int)!String do
  let response = parse_json_value(body)?
  let repo = case field(response, "repositories")? do
    JsonArray([repository]) -> repository
    _ -> return Err("invalid GitHub repository grant")
  end
  if field(repo, "id")? != JsonNumber("#{repository_id}")
    || !granted_read_permissions(field(response, "permissions")?, requested) do
    return Err("invalid GitHub repository grant")
  end
  let expires_at = case field(response, "expires_at")? do
    JsonString(value) -> DateTime.to_unix_ms(DateTime.from_iso8601(value)?)
    _ -> return Err("invalid GitHub installation token expiry")
  end
  let now = DateTime.to_unix_ms(DateTime.utc_now())
  if expires_at <= now || expires_at > now + 3_600_000 do
    return Err("invalid GitHub installation token expiry")
  end
  case field(response, "token")? do
    JsonString(token) when token != "" -> Ok((token, expires_at))
    _ -> Err("invalid GitHub installation token response")
  end
end

# Returns the actor-owned credential and its expiry in Unix milliseconds.
# Each call creates a fresh token for this exact app, installation and repository.
pub fn mint_installation_token(origin :: String,
  client_id :: String,
  private_key_pem :: Bytes,
  repository :: InstallationRepository,
  permissions :: List<RepositoryRead>,
  authorize :: AuthorizeRepository) -> (SecretBytes, Int)!String do
  if !valid_origin(origin)
    || !Regex.is_match(~r/\A[A-Za-z0-9_-]{1,128}\z/, client_id)
    || repository.installation_id <= 0
    || repository.repository_id <= 0
    || List.length(permissions) == 0 do
    return Err("invalid GitHub App token request")
  end
  case authorize(client_id, repository) do
    Ok(true) -> ()
    Ok(false) -> return Err("GitHub App repository is unauthorized")
    Err(_) -> return Err("GitHub App repository authorization failed")
  end
  let names = List.filter([Contents, PullRequests, Deployments, Metadata],
    fn permission -> List.contains(permissions, permission) end)
    |> List.map(read_permission_name)
  let grant = List.map(names, fn name -> (name, JsonString("read")) end)
  let body = encode_json_value(JsonObject([
    ("repository_ids", JsonArray([JsonNumber("#{repository.repository_id}")])),
    ("permissions", JsonObject(grant))
  ]))?
  let jwt = signed_app_jwt(client_id, private_key_pem)?
  let request = Http.build(:post,
    "#{origin}/app/installations/#{repository.installation_id}/access_tokens")
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("Content-Type", "application/json")
    |> Http.header("Authorization", "Bearer #{jwt}")
    |> Http.header("User-Agent", "Bind")
    |> Http.header("X-GitHub-Api-Version", "2026-03-10")
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.max_response_bytes(65536)
    |> Http.body(body)
  case Http.send(request) do
    Err(_) -> Err("GitHub installation token transport failed")
    Ok(response) when response.status != 201 -> Err("GitHub installation token HTTP #{response.status}")
    Ok(response) ->
      case parse_token(response.body, repository.repository_id, names) do
        Err(_) -> Err("invalid GitHub installation token response")
        Ok((token, expires_at)) ->
          case Secret.from_bytes(Bytes.from_utf8(token)) do
            Ok(secret) -> Ok((secret, expires_at))
            Err(_) -> Err("GitHub installation token could not be protected")
          end
      end
  end
end
