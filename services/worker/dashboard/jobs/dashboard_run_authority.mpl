from CoordinatorInputs import DashboardCoordinatorError, retry, scoped
from DashboardCoordinator import DashboardCoordinator
from DashboardObservationReader import dashboard_observation_reader
from DashboardPlannerAuthority import load_dashboard_planner_config, read_dashboard_planner_policy
from DashboardRunJobs import DashboardJobAuthority, read_dashboard_job_placements
from DashboardRuns import DashboardRunRef
from DashboardValidation import DashboardRefreshBudget
from Logs import ClickHouseLogReader, scoped_log_request
from QueryExecution import start_query_executor

fn credential(name :: String) -> String!String do
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if !String.starts_with(directory, "/") do
    return Err("dashboard Jobs requires an absolute credentials directory")
  end
  let malformed = "invalid dashboard Jobs credential: #{name}"
  let bytes = Result.map_err(File.read_bytes("#{directory}/#{name}", 0, 4097),
    fn _ -> "missing dashboard Jobs credential: #{name}" end)?
  if Bytes.length(bytes) > 4096 do return Err(malformed) end
  let value = String.trim(Result.map_err(Bytes.to_utf8(bytes), fn _ -> malformed end)?)
  if value == "" || Regex.is_match(~r/\p{Cc}/, value) do return Err(malformed) end
  Ok(value)
end

fn clickhouse_origin() -> String!String do
  let endpoint = Env.get("BIND_DASHBOARD_RUNS_CLICKHOUSE_URL", "")
  if !Regex.is_match(~r/\A(?:https:\/\/(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\])|http:\/\/(?:127\.0\.0\.1|\[::1\]))(?::[0-9]{1,5})?\/?\z/,
    endpoint) do
    return Err("dashboard Jobs requires a bare HTTPS or loopback HTTP ClickHouse URL")
  end
  Ok(endpoint)
end

fn require_placement(placements :: Map<Int, String>, run :: DashboardRunRef) -> Unit!DashboardCoordinatorError do
  if !Map.has_key(placements, run.project_id) || Map.get(placements, run.project_id) != run.org_id do
    return Err(Stopped("scope_denied"))
  end
  Ok(())
end

fn profile_repository(pool :: PoolHandle, run :: DashboardRunRef) -> Option<Int>!DashboardCoordinatorError do
  let rows = retry(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, run)?
    Pg.query(conn, """
      SELECT repo_id FROM public.project_repositories
      WHERE project_id = $1::bigint AND project_id = public.event_visibility_project()
      ORDER BY repo_id LIMIT 2
      """, ["#{run.project_id}"])
  end))?
  # Use the linked repository only when the project has an unambiguous choice.
  # The coordinator loads the saved profile at the run's cutoff.
  case rows do
    [row] ->
      case String.to_int(Map.get(row, "repo_id")) do
        Some(id) when id > 0 -> Ok(Some(id))
        _ -> Err(Permanent("invalid dashboard profile repository"))
      end
    _ -> Ok(None)
  end
end

fn check_database(pool :: PoolHandle) -> Unit!String do
  let allowed = Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5000ms'", [])?
    let rows = Pg.query(conn, """
      SELECT current_user = 'bind_worker' AND row_security_active('public.projects'::regclass)
        AND row_security_active('public.project_repositories'::regclass)
        AND row_security_active('public.app_profiles'::regclass)
        AND has_function_privilege('public.dashboard_first_events_wake(bigint)', 'EXECUTE')
        AND has_function_privilege('public.dashboard_planner_processing_enabled(bigint)', 'EXECUTE') AS allowed
      """, [])?
    Ok(Map.get(List.head(rows), "allowed") == "t")
  end), fn _ -> "dashboard Jobs database authority unavailable" end)?
  if !allowed do return Err("dashboard Jobs requires scoped bind_worker authority") end
  Ok(())
end

fn check_reader(reader :: ClickHouseLogReader, role :: String) -> Unit!String do
  let error = "dashboard Jobs ClickHouse authority unavailable for #{reader.user}"
  let request = scoped_log_request(reader, 0, 5000, 1024)
    |> Http.body("SELECT currentUser() = '#{reader.user}' AND enabledRoles() = ['#{role}'] FORMAT TSV")
  let response = Result.map_err(Http.send(request), fn _ -> error end)?
  if response.status != 200 || String.trim(response.body) != "1" do return Err(error) end
  Ok(())
end

pub fn load_dashboard_job_authority() -> DashboardJobAuthority!String do
  let path = Env.get("BIND_DASHBOARD_RUNS_PROJECTS_FILE", "")
  if Env.get("BIND_WORKER_ROLE", "") != "trusted" || path == "" do
    return Err("dashboard Jobs requires a configured trusted worker")
  end
  let placements = Result.map_err(read_dashboard_job_placements(path),
    fn _ -> "dashboard Jobs placement file is invalid or unavailable" end)?
  let planner = load_dashboard_planner_config()?
  let database_url = credential("dashboard_runs_database_url")?
  let endpoint = clickhouse_origin()?
  let short = ClickHouseLogReader {
    endpoint: endpoint, user: "bind_dash", password: credential("clickhouse_dash_password")?
  }
  let long = ClickHouseLogReader {
    endpoint: endpoint, user: "bind_dash_long", password: credential("clickhouse_dash_long_password")?
  }
  let stats = ClickHouseLogReader {
    endpoint: endpoint, user: "bind_field_stats", password: credential("clickhouse_field_stats_password")?
  }
  Ok(DashboardJobAuthority {
    database_url: database_url, placements: placements,
    validate: fn pool do
      check_database(pool)?
      check_reader(short, "bind_dash_role")?
      check_reader(long, "bind_dash_long_range_role")?
      check_reader(stats, "bind_field_stats_role")
    end,
    coordinator: fn pool, run do
      require_placement(placements, run)?
      let executor = retry(start_query_executor(short, Some(long)))?
      Ok(DashboardCoordinator {
        pool: pool, executor: executor, refresh: DashboardRefreshBudget { interval_ms: 30_000, query_ms: 1000 },
        profile_repository: fn scoped_run do
          require_placement(placements, scoped_run)?
          profile_repository(pool, scoped_run)
        end,
        statistics_reader: fn scoped_run do
          require_placement(placements, scoped_run)?
          Ok(Some(stats))
        end,
        observe: dashboard_observation_reader(pool, fn scoped_run do
          require_placement(placements, scoped_run)?
          Ok(short)
        end),
        planner_policy: fn scoped_run -> read_dashboard_planner_policy(pool, placements, planner, scoped_run) end
      })
    end
  })
end
