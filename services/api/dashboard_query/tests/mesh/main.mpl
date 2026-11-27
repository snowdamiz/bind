from DashboardQuery.Execution import DashboardQueryBackend
from DeletionJournal import DeletionDecision
from EventVisibility import EventDeletionJournal, EventDeletions
from GithubProvider import github_oauth_from_environment
from Logs import ClickHouseLogReader
from QueryExecution import start_query_executor
from Server import run_with_dashboard_query

fn read_fixture_deletions(pool :: PoolHandle,
  org_id :: String,
  project :: Int) -> DeletionDecision!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [org_id, "#{project}"])?
      let heads = Pg.query(conn,
        """
      SELECT epoch::text, deleted::text FROM fixture_deletion_head
      WHERE project_id = $1::bigint AND public.event_visibility_project() = project_id
      """,
        ["#{project}"])?
      case heads do
        [head] ->
          let epoch = Option.ok_or(String.to_int(Map.get(head, "epoch")),
            "invalid fixture deletion epoch")?
          let deletions = if Map.get(head, "deleted") == "true" do
            EventDeletions.ProjectDeleted
          else
            let rows = Pg.query(conn,
              """
            SELECT rec_seq::text FROM fixture_deletion_records
            WHERE project_id = $1::bigint AND epoch <= $2::bigint
              AND public.event_visibility_project() = project_id ORDER BY rec_seq
            """,
              ["#{project}", "#{epoch}"])?
            let records = for row in rows do
              U64.parse(Map.get(row, "rec_seq"))?
            end
            EventDeletions.ExcludeRecords(records)
          end
          Ok(DeletionDecision {
            journal: EventDeletionJournal { project_id: project, deletions: deletions },
            epoch: epoch
          })
        _ -> Err("missing fixture deletion head")
      end
    end)
end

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
  let backend = DashboardQueryBackend { executor: executor, read_deletions: read_fixture_deletions }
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
