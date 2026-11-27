from GithubProvider import github_oauth_from_environment
from Server import run_api_server

fn main() do
  case run_api_server(github_oauth_from_environment) do
    Ok(_) -> ()
    Err(error) ->
      io_eprintln("api: #{error}")
      Process.exit(1)
  end
end
