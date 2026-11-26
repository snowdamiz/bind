from GithubProvider import github_oauth_from_environment
from Server import run

fn main() do
  case run(github_oauth_from_environment) do
    Ok(_) -> ()
    Err(error) ->
      io_eprintln("api: #{error}")
      Process.exit(1)
  end
end
