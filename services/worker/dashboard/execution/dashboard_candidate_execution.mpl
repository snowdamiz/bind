from CandidatePayload import Candidate, item_spec
from DashboardAdmission import ExecutionHealth
from DashboardLiveValidation import compile_live_query, execute_live_query
from DashboardReferences import DashboardRegistry, dashboard_array, check_item_references, check_query_references, dashboard_member, string
from DashboardRegistrySource import read_dashboard_registry
from DashboardShape import create_dashboard_shape_check
from DashboardValidation import DashboardCompiledQuery, dashboard_group_limit, dashboard_health_warnings, dashboard_query_limits
from DeletionJournal import read_project_deletions
from EventVisibility import EventDeletionJournal, EventDeletions
from QueryExecution import QueryExecutor, QueryScope
from RankIdentity import CandidateKey, candidate_key, key_string
from RecordJson import JsonValue, parse_json_value

pub struct CandidateExecutionBasis do
  org_id :: String
  scope :: QueryScope
  cutoff_ns :: Int
end

pub struct CandidateExecutionRequest do
  candidate :: Candidate
  primitive :: String
end

pub struct CandidateExecutionEvidence do
  key :: CandidateKey
  primitive :: String
  query :: Option<Json>
  health :: ExecutionHealth
  fields :: List<String>
  group_fields :: List<String>
  warnings :: List<String>
  duration_ms :: Option<Int>
end

struct PreparedCandidate do
  evidence :: CandidateExecutionEvidence
  plan :: DashboardCompiledQuery
  group_limit :: Int
end

## The worker uses the same scoped epoch function as the dashboard save route.
## The load stage can capture this basis before it reads candidate inputs.
pub fn read_candidate_query_scope(pool :: PoolHandle, org :: String, project :: Int) -> QueryScope!String do
  if project < 1 || project > 4_294_967_295 do
    return Err("candidate execution requires a UInt32 project")
  end
  let id = "#{project}"
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION READ ONLY", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [org, id])?
    let rows = Pg.query(conn, """
      SELECT registry_epoch::text, deletion_epoch::text FROM public.dashboard_save_basis($1::bigint)
      WHERE decision = 'exclude_records'
      """, [id])?
    case rows do
      [row] ->
        case (String.to_int(Map.get(row, "registry_epoch")), String.to_int(Map.get(row, "deletion_epoch"))) do
          (Some(registry), Some(deletion)) when registry > 0 && deletion >= 0 ->
            Ok(QueryScope { project_id: project, registry_snapshot: registry, deletion_epoch: deletion })
          _ -> Err("candidate execution received invalid dashboard epochs")
        end
      _ -> Err("candidate execution authority is unavailable for the project")
    end
  end)
end

fn check_basis(pool :: PoolHandle, basis :: CandidateExecutionBasis) -> Unit!String do
  let current = read_candidate_query_scope(pool, basis.org_id, basis.scope.project_id)?
  if current.registry_snapshot != basis.scope.registry_snapshot || current.deletion_epoch != basis.scope.deletion_epoch do
    return Err("candidate execution authority changed")
  end
  Ok(())
end

fn draft(request :: CandidateExecutionRequest) -> Json!String do
  let matching = List.filter(request.candidate.presentations, fn view -> view.primitive == request.primitive end)
  case matching do
    [view] when Option.is_none(view.dependency) ->
      Option.ok_or(item_spec(request.candidate, request.primitive, "itm_Execution", "run_Execution"),
        "candidate has no executable Query IR")
    _ -> Err("candidate presentation is unavailable or ambiguous")
  end
end

fn prepare(pool :: PoolHandle, basis :: CandidateExecutionBasis, registry :: DashboardRegistry,
  journal :: EventDeletionJournal, check_shape :: Fun(List<JsonValue>) -> Unit!String,
  spec :: Json, evidence :: CandidateExecutionEvidence) -> PreparedCandidate!String do
  let item = parse_json_value(Json.encode(spec))?
  let query = dashboard_member(item, "query")
  check_shape([item])?
  check_item_references(registry, item, Set.from_list([]))?
  check_query_references(registry, query)?
  let (plan, fields) = compile_live_query(pool, basis.org_id, journal, query, basis.cutoff_ns, true)?
  if plan.project_id != basis.scope.project_id || plan.sql == "" do
    return Err("compiler did not return a scoped query")
  end
  let groups = List.filter(List.map(dashboard_array(dashboard_member(query, "group_by")), string), fn id -> List.contains(fields, id) end)
  Ok(PreparedCandidate {
    evidence: %{evidence | fields: fields, group_fields: groups},
    plan: plan, group_limit: dashboard_group_limit(item)
  })
end

fn prepare_request(pool :: PoolHandle, basis :: CandidateExecutionBasis, registry :: DashboardRegistry,
  journal :: EventDeletionJournal, check_shape :: Fun(List<JsonValue>) -> Unit!String,
  request :: CandidateExecutionRequest) -> Result<PreparedCandidate, CandidateExecutionEvidence> do
  let evidence = CandidateExecutionEvidence { key: candidate_key(request.candidate), primitive: request.primitive,
    query: None, health: ExecutionHealth.Unhealthy, fields: [], group_fields: [], warnings: [], duration_ms: None }
  let spec = case draft(request) do
    Ok(spec) -> spec
    Err(reason) -> return Err(%{evidence | warnings: [reason]})
  end
  let query = case Json.object_get(spec, "query") do
    Ok(query) -> query
    Err(reason) -> return Err(%{evidence | warnings: [reason]})
  end
  let exact = %{evidence | query: Some(query)}
  Result.map_err(prepare(pool, basis, registry, journal, check_shape, spec, exact),
    fn reason -> %{exact | warnings: [reason]} end)
end

fn measure_candidate(executor :: QueryExecutor, basis :: CandidateExecutionBasis,
  prepared :: PreparedCandidate, deadline_ns :: Int) -> CandidateExecutionEvidence do
  let evidence = prepared.evidence
  let limits = dashboard_query_limits(prepared.plan, basis.cutoff_ns)
  case execute_live_query(executor, basis.scope, prepared.plan, limits, Some(deadline_ns)) do
    Ok(result) ->
      let warnings = dashboard_health_warnings(result, prepared.group_limit)
      let health = if List.length(warnings) == 0 do ExecutionHealth.Healthy else ExecutionHealth.Unhealthy end
      %{evidence | health: health, warnings: warnings, duration_ms: Some(result.duration_ms)}
    Err(reason) -> %{evidence | warnings: [reason]}
  end
end

fn measure_wave(executor :: QueryExecutor, basis :: CandidateExecutionBasis,
  candidates :: List<Result<PreparedCandidate, CandidateExecutionEvidence>>) -> List<CandidateExecutionEvidence>!String do
  let deadline = Monotonic.now_nanos() + 5_000_000_000
  let jobs = for candidate in candidates do
    case candidate do
      Ok(prepared) -> Ok(Job.async(fn -> measure_candidate(executor, basis, prepared, deadline) end))
      Err(evidence) -> Err(evidence)
    end
  end
  let outcomes = for job in jobs do
    case job do
      Ok(running) -> Job.await(running)
      Err(evidence) -> Ok(evidence)
    end
  end
  Ok(for outcome in outcomes do
    outcome?
  end)
end

## One durable attempt's ordered execute/fill batch. A stale basis discards the
## entire batch. Candidate failures are individual and retain the exact IR.
pub fn execute_candidate_batch(pool :: PoolHandle, executor :: QueryExecutor, basis :: CandidateExecutionBasis,
  requests :: List<CandidateExecutionRequest>) -> List<CandidateExecutionEvidence>!String do
  if basis.cutoff_ns <= 0 || List.length(requests) > 8 do
    return Err("candidate execution requires a positive run cutoff and at most eight requests")
  end
  let keys = List.map(requests, fn request -> (key_string(candidate_key(request.candidate)), request.primitive) end)
  if List.any(keys, fn((key, _)) -> key == "" end) || Set.size(Set.from_list(keys)) != List.length(keys) do
    return Err("candidate execution requires unique candidate and primitive pairs")
  end
  check_basis(pool, basis)?
  let deletion = read_project_deletions(pool, basis.org_id, basis.scope.project_id)?
  let journal = deletion.journal
  if deletion.epoch != basis.scope.deletion_epoch || journal.project_id != basis.scope.project_id do
    return Err("candidate execution authority changed")
  end
  case journal.deletions do
    EventDeletions.ProjectDeleted -> return Err("candidate execution project is deleted")
    EventDeletions.ExcludeRecords(_) -> ()
  end
  let registry = read_dashboard_registry(pool, basis.org_id, basis.scope.project_id)?
  if registry.project_id != basis.scope.project_id do
    return Err("candidate execution registry project does not match")
  end
  let check_shape = create_dashboard_shape_check()?
  let prepared = List.map(requests, fn request -> prepare_request(pool, basis, registry, journal, check_shape, request) end)
  check_basis(pool, basis)?
  let first = measure_wave(executor, basis, List.take(prepared, 4))?
  check_basis(pool, basis)?
  if List.length(prepared) <= 4 do
    return Ok(first)
  end
  let second = measure_wave(executor, basis, List.drop(prepared, 4))?
  check_basis(pool, basis)?
  Ok(first ++ second)
end
