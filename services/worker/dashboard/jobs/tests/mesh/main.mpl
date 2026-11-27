from DashboardRunJobs import admit_first_dashboard_job, enqueue_admitted_dashboard_job, read_dashboard_job_placements
from DashboardRuns import DashboardRunRef

fn exercise(pool :: PoolHandle, command :: String) -> String!String do
  if command == "migrate" do
    Jobs.migrate(pool)?
    return Ok("migrated")
  end
  let run = DashboardRunRef { project_id: Env.get_int("PROJECT", 0),
    org_id: Env.get("ORG", ""), run_id: Env.get("RUN", "") }
  let placements = read_dashboard_job_placements(Env.get("BIND_DASHBOARD_RUNS_PROJECTS_FILE", ""))?
  if command == "first" do
    return admit_first_dashboard_job(pool, placements, run)
  end
  if command == "enqueue" do
    let job = json { worker: "dashboard.run", version: 1, queue: "dashboard_runs",
      args: json { org_id: run.org_id, project_id: run.project_id,
        run_id: run.run_id, target: Env.get("TARGET", "") } }
    let receipt = Jobs.enqueue(pool, "bind-dashboard-runs", Json.encode(job))?
    return Json.as_string(Json.object_get(Json.parse(receipt)?, "id")?)
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    if command == "observed" do
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [run.org_id, "#{run.project_id}"])?
      let now = Env.get("CHANGE_NS", "")
      let rows = Pg.query(conn, """
        SELECT public.dashboard_run_admit($1::bigint, $2::uuid, 'schema_change', NULL,
          jsonb_build_object('change', 'known_semantic', 'first_change_ns', $3::bigint,
                            'last_change_ns', $3::bigint, 'event_count', 100)) AS status
        """, ["#{run.project_id}", run.run_id, now])?
      let status = Map.get(List.head(rows), "status")
      if status != "admitted" && status != "replay" do return Ok(status) end
    end
    enqueue_admitted_dashboard_job(conn, placements, run)
  end)
end

fn execute() -> String!String do
  if Env.get("COMMAND", "") == "proxy" do
    let response = Http.build(:get, "https://dashboard-provider.invalid/")
      |> Http.timeout(3000)
      |> Http.send()
    case response do
      Ok(_) -> return Err("fixture proxy allowed a connection")
      Err(_) -> return Ok("blocked")
    end
  end
  let pool = Pool.open(Env.get("DB", ""), 1, 1, 5000)?
  let result = exercise(pool, Env.get("COMMAND", ""))
  Pool.close(pool)
  result
end

fn main() do
  case execute() do
    Ok(status) -> println(status)
    Err(reason) ->
      IO.eprintln(reason)
      Process.exit(1)
  end
end
