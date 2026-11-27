from GithubAppConnect import GithubAppConnectError, verify_github_app_connect_loopback

fn error_name(error :: GithubAppConnectError) -> String do
  case error do
    InvalidConnectRequest -> "invalid_request"
    AppCredentialUnavailable -> "credential_unavailable"
    TokenExchangeFailed -> "token_exchange_failed"
    InstallationLookupFailed -> "installation_lookup_failed"
    InstallationNotAccessible -> "installation_not_accessible"
    RepositoryLookupFailed -> "repository_lookup_failed"
    InvalidProviderResponse -> "invalid_response"
    ListingLimitExceeded -> "listing_limit"
    ConnectTimedOut -> "timed_out"
  end
end

fn main() do
  let installation = Option.unwrap_or(String.to_int(Env.get("TEST_INSTALLATION", "")), 0)
  let result = verify_github_app_connect_loopback(Env.get("TEST_OAUTH_ORIGIN", ""),
    Env.get("TEST_API_ORIGIN", ""), Env.get("TEST_CLIENT_ID", ""), Env.get("TEST_SECRET_FILE", ""),
    Env.get("TEST_CONNECT_CODE", ""), installation)
  case result do
    Err(error) -> println("error #{error_name(error)}")
    Ok(connection) ->
      println("installation #{connection.installation_id}")
      for repo in connection.repositories do
        println("#{repo.id}\t#{repo.full_name}\t#{repo.default_branch}\t#{repo.private}")
      end
      ()
  end
end
