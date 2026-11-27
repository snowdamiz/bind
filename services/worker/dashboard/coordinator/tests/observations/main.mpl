from Archetypes import generate_candidates
from CandidatePayload import Candidate
from CoordinatorInputs import DashboardCoordinatorError, DashboardLoadBasis, DashboardObservations, load_dashboard, read_base, retry
from DashboardCandidateExecution import read_candidate_query_scope
from DashboardObservationReader import dashboard_observation_reader
from DashboardRuns import DashboardClaim, DashboardRunRef, DashboardTrigger, admit_dashboard_run, claim_dashboard_run, release_dashboard_attempt
from Logs import ClickHouseLogReader
from QueryExecution import QueryScope

fn candidates(value :: DashboardObservations) -> Json do
  let proposed = List.map(generate_candidates(value.archetypes), fn candidate -> candidate.archetype end)
  json { status: "ok", observations: value, candidates: proposed }
end

fn run(pool :: PoolHandle, reference :: DashboardRunRef) -> Json!DashboardCoordinatorError do
  let command = Env.get("COMMAND", "")
  if command == "admit" do
    let first = DateTime.to_unix_ms(DateTime.utc_now()) * 1000000 - 601000000000
    let status = retry(admit_dashboard_run(pool, reference, FirstStructuredEvents(first, 1, 1)))?
    return Ok(json { status: status })
  end

  let endpoint = Env.get("CLICKHOUSE", "")
  let reader = ClickHouseLogReader { endpoint: endpoint, user: "save_dash", password: "" }
  let observe = dashboard_observation_reader(pool, fn _ -> Ok(reader) end)
  if command == "load" do
    let attempt = case retry(claim_dashboard_run(pool, reference))? do
      Claimed(attempt) -> attempt
      Unavailable(reason) -> return Err(Retry(reason))
    end
    let base = read_base(pool, attempt)?
    let stats = ClickHouseLogReader { endpoint: endpoint, user: "observation_stats", password: "" }
    let loaded = load_dashboard(pool, attempt, base, fn _ -> Ok(Some(stats)) end, observe)?
    let _ = retry(release_dashboard_attempt(pool, attempt))?
    return Ok(candidates(loaded.observations))
  end

  let authority = retry(read_candidate_query_scope(pool, reference.org_id, reference.project_id))?
  let registry = Env.get_int("REGISTRY", authority.registry_snapshot)
  let epoch = Env.get_int("EPOCH", authority.deletion_epoch)
  let approved = %{authority | registry_snapshot: registry, deletion_epoch: epoch}
  let excluded = retry(Json.parse(Env.get("EXCLUDED", "[]")))?
  let expected_base = Env.get_int("OBSERVATION_BASE", 0)
  let basis = DashboardLoadBasis { run: reference, cutoff_ns: Env.get_int("CUTOFF", 0),
    base_revision: if expected_base > 0 do Some(expected_base) else None end,
    authority: approved, excluded_records: excluded }
  Ok(candidates(observe(basis)?))
end

fn main() do
  let pool = Pool.open(Env.get("POSTGRES_URL", ""), 1, 2, 2000)
  case pool do
    Err(reason) -> panic(reason)
    Ok(handle) ->
      let reference = DashboardRunRef { project_id: Env.get_int("PROJECT", 0), org_id: Env.get("ORG", ""),
        run_id: Env.get("RUN_ID", "") }
      let result = case run(handle, reference) do
        Ok(body) -> body
        Err(Retry(reason)) -> json { status: "retry", reason: reason }
        Err(Stopped(reason)) -> json { status: "stopped", reason: reason }
        Err(Permanent(reason)) -> json { status: "permanent", reason: reason }
      end
      Pool.close(handle)
      println(Json.encode(result))
  end
end
