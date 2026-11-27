from CoordinatorInputs import DashboardCoordinatorError
from DashboardCoordinator import (
  DashboardCoordinator, DashboardRunProgress, DashboardRunTarget, coordinate_dashboard_run
)
from DashboardRuns import DashboardRunRef

pub struct DashboardJobAuthority do
  database_url :: String
  placements :: Map<Int, String>
  validate :: Fun(PoolHandle) -> Unit!String
  coordinator :: Fun(PoolHandle, DashboardRunRef) -> DashboardCoordinator!DashboardCoordinatorError
end

pub type FirstDashboardWake do
  FirstDashboardComplete
  FirstDashboardPending(wake_key :: String, retry_ms :: Int)
end

fn namespace() -> String = "bind-dashboard-runs"
fn worker() -> String = "dashboard.run"
fn queue() -> String = "dashboard_runs"
fn version() -> Int = 1

fn uuid(value :: String) -> Bool do
  value != "00000000-0000-0000-0000-000000000000" &&
    Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, value)
end

fn valid_project(project :: Int, org :: String) -> Bool do
  project >= 1 && project <= 4294967295 && uuid(org)
end

pub fn read_dashboard_job_placements(path :: String) -> Map<Int, String>!String do
  let bytes = File.read_bytes(path, 0, 65_536)?
  if Bytes.length(bytes) > 65_535 do return Err("dashboard Jobs placement file exceeds its size limit") end
  let configured = Json.parse(Bytes.to_utf8(bytes)?)?
  let count = Json.array_length(configured)?
  let assignments = for index in 0..count do
    let assignment = Json.array_get(configured, index)?
    let project = Json.as_int(Json.object_get(assignment, "project_id")?)?
    let org = Json.as_string(Json.object_get(assignment, "org_id")?)?
    if !valid_project(project, org) do return Err("invalid dashboard Jobs placement") end
    (project, org)
  end
  let placements = Map.from_list(assignments)
  if Map.size(placements) != count do return Err("duplicate dashboard Jobs placement") end
  Ok(placements)
end

fn trusted() -> Bool = Env.get("BIND_WORKER_ROLE", "") == "trusted"

fn placed_project(placements :: Map<Int, String>, project :: Int, org :: String) -> Bool do
  valid_project(project, org) && Map.has_key(placements, project) && Map.get(placements, project) == org
end

fn placed(placements :: Map<Int, String>, run :: DashboardRunRef) -> Bool do
  placed_project(placements, run.project_id, run.org_id) && uuid(run.run_id)
end

fn target_name(target :: DashboardRunTarget) -> String do
  case target do
    ThroughArrange -> "arrange"
    ThroughFill -> "fill"
    ThroughPublication -> "publication"
  end
end

fn spec(run :: DashboardRunRef, target :: DashboardRunTarget) -> String do
  let stage = target_name(target)
  Json.encode(json {
    worker: worker(), version: version(), queue: queue(),
    request_key: "v#{version()}:#{run.org_id}:#{run.project_id}:#{run.run_id}:#{stage}",
    timeout_ms: 150_000, max_attempts: 30, backoff_base_ms: 1000, backoff_max_ms: 30_000,
    args: json { project_id: run.project_id, org_id: run.org_id, run_id: run.run_id, target: stage }
  })
end

fn identity(run :: DashboardRunRef) -> List<String> = ["#{run.project_id}", run.run_id]

fn scoped(conn :: borrow PgConn, project :: Int, org :: String, timeout_ms :: Int) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '#{timeout_ms}ms'", [])?
  let rows = Pg.query(conn, """
    SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true),
      current_user = 'bind_worker' AND row_security_active('public.projects'::regclass) AS allowed
    """, [org, "#{project}"])?
  if Map.get(List.head(rows), "allowed") != "t" do
    return Err("dashboard Jobs requires scoped bind_worker authority")
  end
  Ok(())
end

fn read_run(conn :: borrow PgConn, run :: DashboardRunRef) -> Json!String do
  let rows = Pg.query(conn, """
    SELECT public.dashboard_run_step($1::bigint, $2::uuid, 'read', NULL, NULL, NULL, NULL)::text AS receipt
    """, identity(run))?
  Json.parse(Map.get(List.head(rows), "receipt"))
end

fn run_status(receipt :: Json) -> String!String do
  Json.as_string(Json.object_get(receipt, "status")?)
end

fn enqueue_arrange(conn :: borrow PgConn, run :: DashboardRunRef) -> String!String do
  let run_receipt = read_run(conn, run)?
  let status = run_status(run_receipt)?
  if status == "active" do
    let job_receipt = Jobs.enqueue_in(conn, namespace(), spec(run, ThroughArrange))?
    if Json.as_string(Json.object_get(run_receipt, "trigger")?)? == "user_request" do
      let job_id = Json.as_string(Json.object_get(Json.parse(job_receipt)?, "id")?)?
      let rows = Pg.query(conn, """
        SELECT public.dashboard_mark_user_request_enqueued($1::bigint, $2::uuid, $3::uuid) AS marked
        """, ["#{run.project_id}", run.run_id, job_id])?
      if Map.get(List.head(rows), "marked") != "t" do return Err("dashboard Arrange handoff could not be recorded") end
    end
    return Ok("queued")
  end
  Ok(status)
end

pub fn poll_user_request_dashboard_job(pool :: PoolHandle, placements :: Map<Int, String>,
  project_id :: Int, org_id :: String) -> Unit!String do
  if !trusted() || !placed_project(placements, project_id, org_id) do
    return Err("project is outside trusted dashboard Jobs placement")
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, project_id, org_id, 1_000)?
    let rows = Pg.query(conn, "SELECT public.dashboard_pending_user_request($1::bigint)::text AS run_id",
      ["#{project_id}"])?
    let id = Map.get(List.head(rows), "run_id")
    if id != "" do
      let run = DashboardRunRef { project_id: project_id, org_id: org_id, run_id: id }
      let _ = enqueue_arrange(conn, run)?
    end
    Ok(())
  end)
end

## Observed signal sources call this in the same transaction as their authoritative admission,
## after it returns admitted or replay. Propagate errors so both writes roll back together.
pub fn enqueue_admitted_dashboard_job(conn :: borrow PgConn, placements :: Map<Int, String>,
  run :: DashboardRunRef) -> String!String do
  if !trusted() || !placed(placements, run) do
    return Err("project is outside trusted dashboard Jobs placement")
  end
  scoped(conn, run.project_id, run.org_id, 5_000)?
  enqueue_arrange(conn, run)
end

## First events are derived by the loader/registry-backed admission function.
## Repeat with the same run ID after an ambiguous commit response.
pub fn admit_first_dashboard_job(pool :: PoolHandle, placements :: Map<Int, String>,
  run :: DashboardRunRef) -> String!String do
  if !trusted() || !placed(placements, run) do return Ok("scope_denied") end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, run.project_id, run.org_id, 5_000)?
    let rows = Pg.query(conn,
      "SELECT status FROM public.dashboard_admit_first_events($1::bigint, $2::uuid)", identity(run))?
    let status = Map.get(List.head(rows), "status")
    if status == "admitted" || status == "replay" do
      let _ = enqueue_arrange(conn, run)?
    end
    Ok(status)
  end)
end

pub fn poll_first_dashboard_job(pool :: PoolHandle, placements :: Map<Int, String>,
  project_id :: Int, org_id :: String, checked :: String) -> FirstDashboardWake!String do
  if !trusted() || !placed_project(placements, project_id, org_id) do
    return Err("project is outside trusted dashboard Jobs placement")
  end
  let hint = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, project_id, org_id, 1_000)?
    let rows = Pg.query(conn, "SELECT * FROM public.dashboard_first_events_wake($1::bigint)", ["#{project_id}"])?
    case rows do
      [hint] -> Ok(hint)
      _ -> Err("missing first structured events wake")
    end
  end)?
  case Map.get(hint, "state") do
    "complete" -> Ok(FirstDashboardComplete)
    "idle" -> Ok(FirstDashboardPending("", 0))
    "candidate" ->
      let key = Map.get(hint, "wake_key")
      if checked == key do
        return Ok(FirstDashboardPending(key, 0))
      end
      let run = DashboardRunRef { project_id: project_id, org_id: org_id, run_id: Map.get(hint, "run_id") }
      case admit_first_dashboard_job(pool, placements, run)? do
        "admitted" | "replay" | "already_triggered" -> Ok(FirstDashboardComplete)
        "not_due" -> Ok(FirstDashboardPending(key, 0))
        "busy" | "scope_denied" | "deletion_changed" | "policy_off" -> Ok(FirstDashboardPending("", 15_000))
        "quota" -> Ok(FirstDashboardPending("", 60_000))
        _ -> Err("unexpected first structured events admission")
      end
    _ -> Err("invalid first structured events wake")
  end
end

fn parse_job(context :: String) -> (DashboardRunRef, DashboardRunTarget)!String do
  let row = Json.parse(context)?
  if Json.as_string(Json.object_get(row, "worker")?)? != worker()
    || Json.as_int(Json.object_get(row, "version")?)? != version()
    || Json.as_string(Json.object_get(row, "queue")?)? != queue() do
    return Err("invalid dashboard Jobs context")
  end
  let args = Json.object_get(row, "args")?
  let run = DashboardRunRef {
    project_id: Json.as_int(Json.object_get(args, "project_id")?)?,
    org_id: Json.as_string(Json.object_get(args, "org_id")?)?,
    run_id: Json.as_string(Json.object_get(args, "run_id")?)?
  }
  case Json.as_string(Json.object_get(args, "target")?)? do
    "arrange" -> Ok((run, ThroughArrange))
    "fill" -> Ok((run, ThroughFill))
    "publication" -> Ok((run, ThroughPublication))
    _ -> Err("invalid dashboard Jobs target")
  end
end

fn complete() -> Json = json { action: "complete" }
fn fail(reason :: String) -> Json = json { action: "fail", reason: reason }
fn discard(reason :: String) -> Json = json { action: "discard", reason: reason }

fn stopped(status :: String) -> Json do
  case status do
    "busy" | "fenced" -> fail("dashboard run lease unavailable")
    "scope_denied" | "not_found" | "deletion_changed" | "registry_changed" | "abandoned" | "expired" | "policy_off" | "stale_revision" ->
      discard("dashboard run stopped: #{status}")
    _ -> fail("unexpected dashboard run state")
  end
end

fn continue_run(pool :: PoolHandle, run :: DashboardRunRef, target :: DashboardRunTarget) -> Json!String do
  let next = case target do
    ThroughArrange -> ThroughFill
    ThroughFill -> ThroughPublication
    ThroughPublication -> return Ok(fail("dashboard publication did not finish"))
  end
  # If the enqueue commits and acknowledgement is lost, retry replays this request key.
  let _ = Jobs.enqueue(pool, namespace(), spec(run, next))?
  Ok(complete())
end

fn minimum_receipts(target :: DashboardRunTarget) -> Int do
  case target do
    ThroughArrange -> 0
    ThroughFill -> 6
    ThroughPublication -> 8
  end
end

fn run_job(authority :: DashboardJobAuthority, pool :: PoolHandle, run :: DashboardRunRef,
  target :: DashboardRunTarget) -> Json!String do
  let receipt = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, run.project_id, run.org_id, 5_000)?
    read_run(conn, run)
  end)?
  let status = run_status(receipt)?
  if status == "finished" do return Ok(complete()) end
  if status != "active" do return Ok(stopped(status)) end
  let count = Json.array_length(Json.object_get(receipt, "stages")?)?
  if count < minimum_receipts(target) do
    return Ok(discard("dashboard Jobs predecessor checkpoint missing"))
  end

  case authority.coordinator(pool, run) do
    Err(_) -> Ok(fail("dashboard observations, readers or planner policy unavailable"))
    Ok(deps) ->
      case coordinate_dashboard_run(deps, run, target) do
        Ok(Checkpointed) -> continue_run(pool, run, target)
        Ok(Published(_)) | Ok(AlreadyPublished(_)) -> Ok(complete())
        Ok(DashboardRunProgress.Unavailable(status)) | Err(Stopped(status)) -> Ok(stopped(status))
        Err(Retry(_)) -> Ok(fail("dashboard coordinator retry"))
        Err(Permanent(_)) -> Ok(discard("dashboard coordinator rejected run"))
      end
  end
end

## Used by a named Jobs handler in each attempt process. Reload the operator authority per attempt.
pub fn handle_dashboard_job(context :: String, load_authority :: Fun() -> DashboardJobAuthority!String) -> String do
  if !trusted() do return Json.encode(discard("dashboard Jobs requires a trusted worker")) end
  let outcome = case parse_job(context) do
    Err(_) -> discard("invalid dashboard Jobs context")
    Ok((run, target)) ->
      case load_authority() do
        Err(_) -> fail("dashboard Jobs production authority unavailable")
        Ok(authority) ->
          if !placed(authority.placements, run) do
            discard("project is outside dashboard Jobs placement")
          else
            case Pool.open(authority.database_url, 1, 4, 5000) do
              Err(_) -> fail("dashboard Jobs database unavailable")
              Ok(pool) ->
                let result = run_job(authority, pool, run, target)
                Pool.close(pool)
                case result do
                  Ok(value) -> value
                  Err(_) -> fail("dashboard Jobs read or handoff failed")
                end
            end
          end
      end
  end
  Json.encode(outcome)
end

pub fn dashboard_job_runner_config() -> Json!String do
  let workers = Json.parse("""[{"worker":"#{worker()}","version":#{version()}}]""")?
  Ok(json {
    namespace: namespace(), queues: Map.from_list([(queue(), 1)]),
    workers: workers, execution: "fresh_process", poll_ms: 250
  })
end
