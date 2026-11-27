from GithubProvider import GithubOAuth, github_oauth_from_environment
from Server import run_api_server

fn mock_github(app_origin :: String, api_origin :: String) -> GithubOAuth!String do
  let github = github_oauth_from_environment(app_origin, api_origin)?
  let provider = Env.get("BIND_FIXTURE_GITHUB_PROVIDER", "")
  Ok(GithubOAuth {
    app_origin: github.app_origin,
    callback_url: github.callback_url,
    client_id: github.client_id,
    client_secret_file: github.client_secret_file,
    authorize_url: provider <> "/login/oauth/authorize",
    token_url: provider <> "/login/oauth/access_token",
    api_url: provider
  })
end

fn main() do
  case run_api_server(mock_github) do
    Ok(_) -> ()
    Err(error) ->
      io_eprintln("api fixture: #{error}")
      Process.exit(1)
  end
end
