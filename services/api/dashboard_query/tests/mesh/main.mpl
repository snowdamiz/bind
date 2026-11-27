from DashboardQuery.Execution import DashboardQueryBackend
from DeletionJournal import read_project_deletions
from GithubProvider import github_oauth_from_environment
from Logs import ClickHouseLogReader
from QueryExecution import start_query_executor
from Server import run_with_dashboard_query

fn serve() -> Unit!String do
  let endpoint = Env.get("BIND_CLICKHOUSE_URL", "")
  let hot = ClickHouseLogReader {
    endpoint: endpoint,
    user: "bind_dash",
    password: Env.get("FIXTURE_HOT_PASSWORD", "")
  }
  let cold = ClickHouseLogReader {
    endpoint: endpoint,
    user: "bind_dash_long",
    password: Env.get("FIXTURE_COLD_PASSWORD", "")
  }
  let executor = start_query_executor(hot, cold)?
  let backend = DashboardQueryBackend { executor: executor, read_deletions: read_project_deletions }
  run_with_dashboard_query(github_oauth_from_environment, Some(backend))
end

fn main() do
  case serve() do
    Ok(_) -> ()
    Err(error) ->
      io_eprintln(error)
      Process.exit(1)
  end
end
