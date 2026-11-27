from CandidatePayload import Candidate, CandidateQuery, chart, json_literal
from DashboardAdmission import ExecutionHealth
from DashboardCandidateExecution import (CandidateExecutionBasis, CandidateExecutionRequest,
  execute_candidate_batch, read_candidate_query_scope
)
from Logs import ClickHouseLogReader
from QueryExecution import start_query_executor
from RankIdentity import key_string

fn run() -> Unit!String do
  let pool = Pool.open(Env.get("EXECUTION_PG", ""), 1, 2, 2000)?
  let project = Env.get_int("EXECUTION_PROJECT", 1)
  let org = Env.get("EXECUTION_ORG", "")
  let captured = read_candidate_query_scope(pool, org, project)?
  let basis = CandidateExecutionBasis { org_id: org, cutoff_ns: Env.get_int("EXECUTION_CUTOFF", 0),
    scope: %{captured | registry_snapshot: captured.registry_snapshot + Env.get_int("EXECUTION_REGISTRY_DELTA", 0),
      deletion_epoch: captured.deletion_epoch + Env.get_int("EXECUTION_DELETION_DELTA", 0)} }
  let endpoint = Env.get("EXECUTION_CLICKHOUSE", "")
  let hot = ClickHouseLogReader { endpoint: endpoint, user: "save_dash", password: "" }
  let cold = ClickHouseLogReader { endpoint: endpoint, user: "save_dash_long", password: "" }
  let executor = start_query_executor(hot, Some(cold))?
  let input = Json.parse(File.read(Env.get("EXECUTION_CASES", ""))?)?
  let requests = for index in 0..Json.array_length(input)? do
    let row = Json.array_get(input, index)?
    let key = Json.as_string(Json.object_get(row, "key")?)?
    let query = Json.object_get(row, "query")?
    let candidate = Candidate { key: key, archetype: "throughput", bound_ids: [], title: "Candidate #{key}",
      reason: "Trial data", page: "Overview", relevance_percent: 100, query: CandidateQuery.Executable(query),
      presentations: [chart("line", "number", false)] }
    CandidateExecutionRequest { candidate: candidate, primitive: "timeseries" }
  end
  let results = execute_candidate_batch(pool, executor, basis, requests)?
  for result in results do
    let key = key_string(result.key)
    let query = Option.unwrap_or(result.query, json_literal("null"))
    let healthy = result.health == ExecutionHealth.Healthy
    println(Json.encode(json { key: key, primitive: result.primitive, query: query, healthy: healthy,
      fields: result.fields, group_fields: result.group_fields, warnings: result.warnings, duration_ms: result.duration_ms }))
  end
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(reason) -> println(Json.encode(json { error: reason }))
  end
end
