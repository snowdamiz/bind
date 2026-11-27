from OauthForm import encode_component
from RecordJson import JsonValue, parse_json_value

pub struct GithubConnectRepository do
  id :: Int
  full_name :: String
  default_branch :: String
  private :: Bool
end

pub struct VerifiedGithubAppConnection do
  installation_id :: Int
  repositories :: List<GithubConnectRepository>
end

pub type GithubAppConnectError do
  InvalidConnectRequest
  AppCredentialUnavailable
  TokenExchangeFailed
  InstallationLookupFailed
  InstallationNotAccessible
  RepositoryLookupFailed
  InvalidProviderResponse
  ListingLimitExceeded
  ConnectTimedOut
end

fn page_size() -> Int do
  100
end

fn max_pages() -> Int do
  10
end

fn send_ok(request :: Int,
  max_bytes :: Int,
  deadline :: Int,
  failed :: GithubAppConnectError) -> HttpResponse!GithubAppConnectError do
  let remaining_ms = (deadline - Monotonic.now_nanos()) / 1_000_000
  if remaining_ms <= 0 do
    Http.cancel(request)
    return Err(ConnectTimedOut)
  end
  let timeout_ms = if remaining_ms < 5000 do remaining_ms else 5000 end
  let result = request
    |> Http.timeout(timeout_ms)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(max_bytes)
    |> Http.send()
  if (deadline - Monotonic.now_nanos()) / 1_000_000 <= 0 do
    return Err(ConnectTimedOut)
  end
  case result do
    Ok(response) when response.status == 200 -> Ok(response)
    _ -> Err(failed)
  end
end

fn parse_body(response :: HttpResponse) -> List<(String, JsonValue)>!GithubAppConnectError do
  case parse_json_value(response.body) do
    Ok(JsonObject(members)) -> Ok(members)
    _ -> Err(InvalidProviderResponse)
  end
end

fn members_named(members :: List<(String, JsonValue)>, key :: String) -> List<(String, JsonValue)> do
  List.filter(members, fn member -> Tuple.first(member) == key end)
end

fn field(members :: List<(String, JsonValue)>, key :: String) -> JsonValue!GithubAppConnectError do
  case members_named(members, key) do
    [(_, value)] -> Ok(value)
    _ -> Err(InvalidProviderResponse)
  end
end

fn read_client_secret(path :: String) -> String!GithubAppConnectError do
  case File.read(path) do
    Ok(contents) ->
      let secret = String.trim(contents)
      if Regex.is_match(~r/\A[!-~]{1,1024}\z/, secret) do
        Ok(secret)
      else
        Err(AppCredentialUnavailable)
      end
    Err(_) -> Err(AppCredentialUnavailable)
  end
end

fn exchange_code(origin :: String,
  client_id :: String,
  client_secret_file :: String,
  code :: String,
  deadline :: Int) -> String!GithubAppConnectError do
  let secret = read_client_secret(client_secret_file)?
  let body = "client_id=#{encode_component(client_id)}&client_secret=#{encode_component(secret)}"
    <> "&code=#{encode_component(code)}"
  let request = Http.build(:post, "#{origin}/login/oauth/access_token")
    |> Http.header("Accept", "application/json")
    |> Http.header("Content-Type", "application/x-www-form-urlencoded")
    |> Http.header("User-Agent", "Bind")
    |> Http.body(body)
  let response = send_ok(request, 16_384, deadline, TokenExchangeFailed)?
  let members = parse_body(response)?
  if List.any(["error", "error_description", "error_uri"],
    fn key -> members_named(members, key) != [] end) do
    return Err(TokenExchangeFailed)
  end
  if field(members, "token_type")? != JsonString("bearer")
    || field(members, "scope")? != JsonString("") do
    return Err(InvalidProviderResponse)
  end
  case field(members, "access_token")? do
    JsonString(token) when String.length(token) <= 1024
      && Regex.is_match(~r/\Aghu_[A-Za-z0-9._~+\/-]+=*\z/, token) -> Ok(token)
    _ -> Err(InvalidProviderResponse)
  end
end

fn nonnegative_int(value :: JsonValue) -> Int!GithubAppConnectError do
  case value do
    JsonNumber(token) when Regex.is_match(~r/\A(?:0|[1-9][0-9]{0,18})\z/, token) ->
      case String.to_int(token) do
        Some(number) -> Ok(number)
        None -> Err(InvalidProviderResponse)
      end
    _ -> Err(InvalidProviderResponse)
  end
end

fn row_id(members :: List<(String, JsonValue)>) -> Int!GithubAppConnectError do
  let id = nonnegative_int(field(members, "id")?)?
  if id == 0 do Err(InvalidProviderResponse) else Ok(id) end
end

fn installation(row :: JsonValue) -> (Int, Int)!GithubAppConnectError do
  case row do
    JsonObject(members) ->
      let id = row_id(members)?
      Ok((id, id))
    _ -> Err(InvalidProviderResponse)
  end
end

fn repository(row :: JsonValue) -> (Int, GithubConnectRepository)!GithubAppConnectError do
  case row do
    JsonObject(members) ->
      let id = row_id(members)?
      let full_name = field(members, "full_name")?
      let branch = field(members, "default_branch")?
      let private = field(members, "private")?
      case (full_name, branch, private) do
        (JsonString(name), JsonString(branch_name), JsonBool(is_private)) ->
          if !Regex.is_match(~r/\A[A-Za-z0-9-]{1,100}\/[A-Za-z0-9._-]{1,100}\z/, name)
            || branch_name == "" || String.length(branch_name) > 1024
            || Regex.is_match(~r/[\x00-\x20\x7f-\x9f]/, branch_name) do
            return Err(InvalidProviderResponse)
          end
          Ok((id, GithubConnectRepository {
            id: id, full_name: name, default_branch: branch_name, private: is_private
          }))
        _ -> Err(InvalidProviderResponse)
      end
    _ -> Err(InvalidProviderResponse)
  end
end

fn link_matches(target :: String, endpoint :: String, page :: Int) -> Bool do
  target == "#{endpoint}?per_page=#{page_size()}&page=#{page}"
    || target == "#{endpoint}?page=#{page}&per_page=#{page_size()}"
end

fn check_links(links :: List<String>,
  endpoint :: String,
  page :: Int,
  last :: Int,
  seen :: Set<String>) -> Unit!GithubAppConnectError do
  case links do
    [] ->
      if Set.contains(seen, "next") == (page < last) do
        Ok(())
      else
        Err(InvalidProviderResponse)
      end
    entry :: rest ->
      case Regex.captures(~r/\A<([^>]+)>;[ \t]*rel="(first|prev|next|last)"\z/, String.trim(entry)) do
        Some(parts) ->
          let rel = List.get(parts, 2)
          let expected = case rel do
            "first" when page > 1 -> 1
            "prev" when page > 1 -> page - 1
            "next" when page < last -> page + 1
            "last" when page < last -> last
            _ -> 0
          end
          if expected == 0 || Set.contains(seen, rel)
            || !link_matches(List.get(parts, 1), endpoint, expected) do
            return Err(InvalidProviderResponse)
          end
          check_links(rest, endpoint, page, last, Set.add(seen, rel))
        None -> Err(InvalidProviderResponse)
      end
  end
end

fn collect_rows<T>(rows :: List<JsonValue>,
  decode :: Fun(JsonValue) -> (Int, T)!GithubAppConnectError,
  seen :: Set<Int>,
  values :: List<T>) -> (Set<Int>, List<T>)!GithubAppConnectError do
  case rows do
    [] -> Ok((seen, List.reverse(values)))
    row :: rest ->
      let (id, value) = decode(row)?
      if Set.contains(seen, id) do
        return Err(InvalidProviderResponse)
      end
      collect_rows(rest, decode, Set.add(seen, id), [value] ++ values)
  end
end

fn read_pages<T>(endpoint :: String,
  key :: String,
  token :: String,
  decode :: Fun(JsonValue) -> (Int, T)!GithubAppConnectError,
  failed :: GithubAppConnectError,
  deadline :: Int,
  page :: Int,
  previous_total :: Option<Int>,
  seen :: Set<Int>,
  pages :: List<List<T>>) -> List<T>!GithubAppConnectError do
  let request = Http.build(:get, "#{endpoint}?per_page=#{page_size()}&page=#{page}")
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("Authorization", "Bearer #{token}")
    |> Http.header("User-Agent", "Bind")
    |> Http.header("X-GitHub-Api-Version", "2026-03-10")
  let response = send_ok(request, 1_048_576, deadline, failed)?
  let members = parse_body(response)?
  if List.any(["error", "message"], fn name -> members_named(members, name) != [] end) do
    return Err(InvalidProviderResponse)
  end
  case members_named(members, "incomplete_results") do
    [] -> ()
    [(_, JsonBool(false))] -> ()
    _ -> return Err(InvalidProviderResponse)
  end
  let total = nonnegative_int(field(members, "total_count")?)?
  if total > page_size() * max_pages() do
    return Err(ListingLimitExceeded)
  end
  if previous_total != None && previous_total != Some(total) do
    return Err(InvalidProviderResponse)
  end
  let remaining = total - (page - 1) * page_size()
  let expected = if remaining > page_size() do page_size() else remaining end
  let rows = case field(members, key)? do
    JsonArray(rows) when List.length(rows) == expected -> rows
    _ -> return Err(InvalidProviderResponse)
  end
  let last = if total == 0 do 1 else (total - 1) / page_size() + 1 end
  # GitHub pagination links corroborate the count. Every request URL is built locally.
  let links = if Map.has_key(response.headers, "link") do
    String.split(Map.get(response.headers, "link"), ",")
  else
    []
  end
  check_links(links, endpoint, page, last, Set.new())?
  let (next_seen, decoded) = collect_rows(rows, decode, seen, [])?
  if Monotonic.now_nanos() >= deadline do
    return Err(ConnectTimedOut)
  end
  let next_pages = [decoded] ++ pages
  if page == last do
    Ok(List.flatten(List.reverse(next_pages)))
  else
    read_pages(endpoint, key, token, decode, failed, deadline, page + 1, Some(total),
      next_seen, next_pages)
  end
end

fn verify(oauth_origin :: String,
  api_origin :: String,
  client_id :: String,
  client_secret_file :: String,
  code :: String,
  installation_id :: Int) -> VerifiedGithubAppConnection!GithubAppConnectError do
  if installation_id <= 0 || !Regex.is_match(~r/\A[A-Za-z0-9_-]{1,128}\z/, client_id)
    || !Regex.is_match(~r/\A[!-~]{1,1024}\z/, code) do
    return Err(InvalidConnectRequest)
  end
  let deadline = Monotonic.now_nanos() + 15_000_000_000
  let token = exchange_code(oauth_origin, client_id, client_secret_file, code, deadline)?
  let endpoint = "#{api_origin}/user/installations"
  let installations = read_pages(endpoint, "installations", token, installation,
    InstallationLookupFailed, deadline, 1, None, Set.new(), [])?
  if !List.contains(installations, installation_id) do
    return Err(InstallationNotAccessible)
  end
  let repositories = read_pages("#{endpoint}/#{installation_id}/repositories", "repositories",
    token, repository, RepositoryLookupFailed, deadline, 1, None, Set.new(), [])?
  Ok(VerifiedGithubAppConnection { installation_id: installation_id, repositories: repositories })
end

# Call after validating the pending connect state and admitting this code for exchange.
pub fn verify_github_app_connect(client_id :: String,
  client_secret_file :: String,
  code :: String,
  installation_id :: Int) -> VerifiedGithubAppConnection!GithubAppConnectError do
  verify("https://github.com", "https://api.github.com", client_id, client_secret_file, code,
    installation_id)
end

fn loopback(origin :: String) -> Bool do
  case Regex.captures(~r/\Ahttp:\/\/127\.0\.0\.1:([1-9][0-9]{0,4})\z/, origin) do
    Some(parts) -> Option.unwrap_or(String.to_int(List.get(parts, 1)), 65536) <= 65535
    None -> false
  end
end

pub fn verify_github_app_connect_loopback(oauth_origin :: String,
  api_origin :: String,
  client_id :: String,
  client_secret_file :: String,
  code :: String,
  installation_id :: Int) -> VerifiedGithubAppConnection!GithubAppConnectError do
  if !loopback(oauth_origin) || !loopback(api_origin) do
    return Err(InvalidConnectRequest)
  end
  verify(oauth_origin, api_origin, client_id, client_secret_file, code, installation_id)
end
