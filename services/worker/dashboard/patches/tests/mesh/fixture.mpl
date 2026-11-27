from CandidatePayload import Candidate, CandidateQuery, aggregate, array, chart, event_source, series, tile
from DashboardAdmission import ExecutionHealth
from DashboardPatches import PatchAssembly, assemble_dashboard_patches
from DashboardRanking import RankedCandidate, RankedPresentation, ScoreReasons
from DashboardRuns import DashboardChangeBudget
from PatchEvidence import CandidateAdmission, PatchBase, PatchEvidence
from PatchSnapshot import PatchLayout, read_layout
from PatchTypes import ItemEvidence, PatchOperation, PatchText, PlannerCandidate, PlannerResponse, ScopeChoices
from RankIdentity import candidate_key, visible_identity
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub fn check(condition :: Bool, message :: String) -> Unit do
  if !condition do panic(message) end
end

pub fn unwrap<T>(value :: T!String) -> T do
  case value do
    Ok(result) -> result
    Err(reason) ->
      panic(reason)
      unwrap(value)
  end
end

pub fn blank() -> PatchBase do
  PatchBase { project_id: 1, run: "run_Fixture", revision: None,
    snapshot: """{"spec_version":1,"pages":[],"items":[]}""" }
end

pub fn evidence(rows :: List<CandidateAdmission>) -> PatchEvidence do
  PatchEvidence { candidates: rows, current: [], retirements: Map.new(), events: [],
    suppressed_renames: [], scope: ScopeChoices { env: ["production"], services: [], release: [] },
    now: 1_800_000_000 }
end

pub fn copy(title :: String) -> PatchText do
  PatchText { title: title, description: None }
end

pub fn fixture_candidate(index :: Int, scalar :: Bool) -> (PlannerCandidate, CandidateAdmission) do
  let event = "evt_Metric#{index}"
  let measures = [aggregate("count", "count")]
  let ir = if scalar do
    json { kind: "scalar", source: event_source(event), time: json { range: "30d" }, measures: array(measures) }
  else
    series(event_source(event), measures, ["fld_Region"], "30d", "1d", false)
  end
  let view = if scalar do tile("integer", "up", false) else chart("line", "integer", false) end
  let draft = Candidate { key: Crypto.sha256_hex(Bytes.from_utf8("fixture-#{index}")), archetype: "event_count", bound_ids: [event], title: "Event counts",
    reason: "Shows observed events.", page: "Overview", relevance_percent: 100,
    query: CandidateQuery.Executable(ir), presentations: [view] }
  let key = candidate_key(draft)
  let identity = unwrap(visible_identity(Some(ir), Some(key), Some(draft.archetype), view.primitive, []))
  let score = ScoreReasons { base_relevance: 1.0, profile_boost: false, relevance: 1.0,
    volume: 1.0, health: 1.0, coverage: 1.0, novelty: 1.0, usage: 1.0 }
  let ranked = RankedCandidate { candidate: draft,
    presentations: [RankedPresentation { identity: identity, score: 0.8, reasons: score }] }
  let offered = ItemEvidence { groupable: !scalar, fields: ["fld_Region"], options: [],
    text_tokens: [], fallback: copy("Event counts") }
  let planner = PlannerCandidate { id: "c#{index}", ranked: ranked, primitive: view.primitive,
    scalar_measure: if scalar do Some("count") else None end, evidence: offered }
  let admitted = CandidateAdmission { key: key, primitive: view.primitive, query: ir, health: ExecutionHealth.Healthy,
    fields: ["fld_Region"], group_fields: if scalar do [] else ["fld_Region"] end }
  (planner, admitted)
end

pub fn run_fixture(base :: PatchBase, budget :: DashboardChangeBudget, admitted :: PatchEvidence,
  ops :: List<PatchOperation>) -> PatchAssembly do
  let plan = PlannerResponse { run: base.run, base_revision: base.revision, ops: ops, dropped: [] }
  unwrap(assemble_dashboard_patches(base, plan, budget, admitted))
end

pub fn layout(snapshot :: String) -> PatchLayout do
  unwrap(read_layout(unwrap(parse_json_value(snapshot))))
end

pub fn snapshot(pages :: List<JsonValue>, items :: List<JsonValue>) -> String do
  unwrap(encode_json_value(JsonValue.JsonObject([("spec_version", JsonValue.JsonNumber("1")),
    ("pages", JsonValue.JsonArray(pages)), ("items", JsonValue.JsonArray(items))])))
end
