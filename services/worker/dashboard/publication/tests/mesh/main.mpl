from AcceptedPatchWire import apply_dashboard_suggestion
from CandidatePayload import Candidate, CandidateQuery, chart
from DashboardAdmission import ExecutionHealth
from DashboardCandidateExecution import (
  CandidateExecutionBasis, CandidateExecutionEvidence, CandidateExecutionRequest,
  execute_candidate_batch, read_candidate_query_scope
)
from DashboardLiveValidation import dashboard_save_dependencies
from DashboardPatches import PatchAssembly, assemble_dashboard_patches
from DashboardPublication import (
  DashboardPublicationReceipt, DashboardPublicationResult, ValidatedDashboardSnapshot,
  publish_dashboard_run
)
from DashboardRanking import RankedCandidate, RankedPresentation, ScoreReasons
from DashboardRetirement import FieldStatus, RetirementEvidence
from DashboardRuns import DashboardClaim, DashboardRunAttempt, DashboardRunRef, claim_dashboard_run, dashboard_change_budget
from DashboardSuggestions import DashboardSuggestionAcceptance, DashboardSuggestionActor, accept_dashboard_suggestion
from DashboardValidation import DashboardRefreshBudget, DashboardValidationScope, validate_dashboard_snapshot
from DeletionJournal import read_project_deletions
from Logs import ClickHouseLogReader
from PatchEvidence import CandidateAdmission, PatchBase, PatchEvidence
from PatchSnapshot import PatchLayout, id_of, read_layout, remove_member, write_layout
from PatchTypes import (
  ItemEvidence, ItemRef, PageIcon, PageRef, PatchOperation, PatchText, PlannerCandidate,
  PlannerResponse, ScopeChoices, SectionRef, SizePreset, TextTarget
)
from PublicationOffers import refresh_patch_evidence
from QueryExecution import QueryExecutor, start_query_executor
from RankIdentity import candidate_key, visible_identity
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn ref() -> DashboardRunRef do
  DashboardRunRef { project_id: Env.get_int("PROJECT", 0), org_id: Env.get("ORG", ""), run_id: Env.get("RUN", "") }
end

fn copy(title :: String) -> PatchText = PatchText { title: title, description: None }

fn executor() -> QueryExecutor!String do
  let endpoint = Env.get("CLICKHOUSE", "")
  let hot = ClickHouseLogReader { endpoint: endpoint, user: "save_dash", password: "" }
  let cold = ClickHouseLogReader { endpoint: endpoint, user: "save_dash_long", password: "" }
  start_query_executor(hot, Some(cold))
end

fn candidate(value :: Json) -> Candidate!String do
  let label = Json.as_string(Json.object_get(value, "env")?)?
  let archetype = Json.as_string(Json.object_get(value, "archetype")?)?
  let query = Json.object_get(value, "query")?
  Ok(Candidate { key: Crypto.sha256_hex(Bytes.from_utf8(label)), archetype: archetype,
    bound_ids: ["evt_Sales"], title: "Sales activity", reason: "Sales events in the observed service.",
    page: "Overview", relevance_percent: 100, query: CandidateQuery.Executable(query),
    presentations: [chart("line", "number", false)] })
end

fn choice(draft :: Candidate, index :: Int, admission :: CandidateAdmission) -> PlannerCandidate!String do
  let identity = visible_identity(Some(admission.query), Some(admission.key), Some(draft.archetype),
    admission.primitive, [])?
  let reasons = ScoreReasons { base_relevance: 1.0, profile_boost: false, relevance: 1.0,
    volume: 1.0, health: 1.0, coverage: 1.0, novelty: 1.0, usage: 1.0 }
  let ranked = RankedCandidate { candidate: draft,
    presentations: [RankedPresentation { identity: identity, score: if Env.get("LOW_SCORE", "") == "yes" do 0.4 else 0.8 end, reasons: reasons }] }
  let words = ItemEvidence { groupable: false, fields: admission.fields, options: [], text_tokens: [],
    fallback: copy("Sales activity") }
  Ok(PlannerCandidate { id: "c#{index}", ranked: ranked, primitive: admission.primitive,
    scalar_measure: None, evidence: words })
end

fn candidates(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> (List<PlannerCandidate>, List<CandidateAdmission>)!String do
  let inputs = Json.parse(Env.get("CANDIDATES", "[]"))?
  if Json.array_length(inputs)? == 0 do return Ok(([], [])) end
  let drafts = for i in 0..Json.array_length(inputs)? do
    let draft = candidate(Json.array_get(inputs, i)?)?
    draft
  end
  let run = attempt.run
  let scope = read_candidate_query_scope(pool, run.org_id, run.project_id)?
  let basis = CandidateExecutionBasis { org_id: run.org_id, cutoff_ns: attempt.cutoff_ns, scope: scope }
  let requests = List.map(drafts, fn draft -> CandidateExecutionRequest { candidate: draft, primitive: "timeseries" } end)
  let results = execute_candidate_batch(pool, executor()?, basis, requests)?
  let admissions = for result in results do
    if result.health != ExecutionHealth.Healthy do
      return Err("fixture candidate failed execution: #{String.join(result.warnings, ", ")}")
    end
    let query = Option.ok_or(result.query, "fixture candidate query was unavailable")?
    CandidateAdmission { key: result.key, primitive: result.primitive, query: query, health: result.health,
      fields: result.fields, group_fields: result.group_fields }
  end
  let pairs = List.zip(drafts, admissions)
  let choices = for i in 0..List.length(pairs) do
    let (draft, admission) = List.get(pairs, i)
    let planned = choice(draft, i, admission)?
    planned
  end
  Ok((choices, admissions))
end

fn validate(pool :: PoolHandle, run :: DashboardRunRef, raw :: String, agent :: Bool) -> String!String do
  let scope = read_candidate_query_scope(pool, run.org_id, run.project_id)?
  let deletion = read_project_deletions(pool, run.org_id, run.project_id)?
  let engine = if Env.get("CLICKHOUSE", "") == "" do None else Some(executor()?) end
  let deps = dashboard_save_dependencies(pool, run.org_id, deletion.journal, scope, engine)
  let refresh = DashboardRefreshBudget { interval_ms: 30000, query_ms: 1000 }
  let now = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  validate_dashboard_snapshot(raw, DashboardValidationScope { project_id: run.project_id, now_ns: now,
    agent: agent, refresh: refresh }, deps)
end

fn validation(pool :: PoolHandle, attempt :: DashboardRunAttempt, base :: PatchBase, plan :: PlannerResponse,
  evidence :: PatchEvidence) -> Option<ValidatedDashboardSnapshot>!String do
  let draft = assemble_dashboard_patches(base, plan, dashboard_change_budget(attempt)?, evidence)?
  if List.length(draft.changes) == 0 do return Ok(None) end
  let value = parse_json_value(draft.snapshot)?
  let layout = read_layout(value)?
  let raw = encode_json_value(write_layout(value, %{layout | items: List.map(layout.items,
    fn item -> remove_member(item, "validation") end)}))?
  let snapshot = validate(pool, attempt.run, raw, true)?
  let snapshot = if Env.get("BAD_SNAPSHOT", "") == "yes" do String.replace(snapshot, "Overview", "Altered overview")
    else snapshot end
  Ok(Some(ValidatedDashboardSnapshot { snapshot: snapshot }))
end

fn rename(target :: TextTarget, title :: String) -> PatchOperation do
  PatchOperation.SetText(target, copy(title))
end

fn patches(choices :: List<PlannerCandidate>, target :: TextTarget) -> List<PatchOperation> do
  let page = PageRef.AddedPage("p1")
  let section = SectionRef.AddedSection("s1")
  let layout = [
    PatchOperation.AddPage(page, "Overview", PageIcon.Overview, None),
    PatchOperation.AddSection(page, section, "Activity", None)
  ]
  let note = PatchOperation.AddNote(section, "Observed activity from the project.", [])
  case Env.get("PLAN", "") do
    "candidates" ->
      layout ++ List.map(choices, fn choice -> PatchOperation.AddItem(section, choice, copy("Sales activity"), SizePreset.Medium) end)
    "repair" ->
      [PatchOperation.ReplaceItem(ItemRef.CurrentItem(Env.get("ITEM", "")), List.head(choices), copy("Repaired sales"))]
    "rename" ->
      [rename(target, "Intermediate heading"), rename(target, "Published heading")]
    "round_trip_rename" ->
      [rename(target, "Intermediate heading"), rename(target, "Published heading"), rename(target, "Orders")]
    "mixed" -> layout ++ [note, rename(target, "Review this rename")]
    _ -> layout ++ [note]
  end
end

fn barrier() -> Unit!String do
  let ready = Env.get("READY", "")
  if ready == "" do return Ok(()) end
  let _ = File.write(ready, "ready")?
  let release = Env.get("RELEASE", "")
  for _ in 0..1000 do
    if File.exists(release) do return Ok(()) end
    Timer.sleep(10)
  end
  Err("fixture barrier timed out")
end

fn receipt(status :: String, result :: DashboardPublicationReceipt) -> Json do
  let head = case result.revision do
    Some(value) -> Json.encode_int(value)
    None -> "null"
  end
  let revision = case Json.parse(head) do Ok(value) -> value; Err(reason) -> panic(reason) end
  json { status: status, revision: revision, evidence: result.evidence }
end

fn publish(pool :: PoolHandle) -> Json!String do
  let attempt = case claim_dashboard_run(pool, ref())? do
    Claimed(lease) -> lease
    Unavailable(status) -> return Ok(json { status: status })
  end
  let run = attempt.run
  let (choices, admissions) = candidates(pool, attempt)?
  let retirement = RetirementEvidence { created_at: 0, no_data_days: 0, item_views_30d: 0,
    page_views_30d: 0, fields: FieldStatus.RetiredFieldWithRepair }
  let retirements = Map.from_list([(Env.get("ITEM", ""), retirement)])
  let evidence = PatchEvidence { candidates: admissions, current: [], retirements: retirements, suppressed_renames: [],
    events: [], scope: ScopeChoices { env: [], services: [], release: [] }, now: attempt.cutoff_ns / 1_000_000_000 }
  let base = PatchBase { project_id: run.project_id, run: run.run_id,
    revision: Option.map(attempt.base_revision, fn head -> "#{head}" end), snapshot: File.read(Env.get("BASE", ""))? }
  let page_id = Env.get("PAGE", "pg_Orders")
  let target = TextTarget.PageTitle(PageRef.CurrentPage(page_id))
  let operations = patches(choices, target)
  let plan = PlannerResponse { run: run.run_id, base_revision: base.revision, ops: operations, dropped: [] }
  let current = Repo.transaction(pool, fn(conn :: borrow PgConn) -> refresh_patch_evidence(conn, run, plan, evidence) end)?
  let checked = validation(pool, attempt, base, plan, current)?
  let base = if Env.get("BAD_BASE", "") == "yes" do %{base | snapshot: String.replace(base.snapshot, Json.encode_string("Orders"), Json.encode_string("Forged orders"))}
    else base end
  let scope = read_candidate_query_scope(pool, run.org_id, run.project_id)?
  barrier()?
  let recorded = case publish_dashboard_run(pool, attempt, scope.registry_snapshot, base, plan, evidence, checked)? do
    Committed(result) -> receipt("committed", result)
    Replayed(result) -> receipt("replayed", result)
    PublicationBlocked(status) -> json { status: status }
  end
  # Keep the dynamic page ID live through nested planner refs on the pinned compiler.
  if page_id != Env.get("PAGE", "pg_Orders") do return Err("fixture target changed") end
  if Env.get("REPLAY", "") == "yes" do
    let replay = case publish_dashboard_run(pool, attempt, scope.registry_snapshot, base, plan, evidence, checked)? do
      Replayed(result) -> receipt("replayed", result)
      _ -> return Err("expected the original publication receipt on replay")
    end
    Ok(json { first: recorded, replay: replay })
  else
    Ok(recorded)
  end
end

fn accept(pool :: PoolHandle) -> Json!String do
  let run = ref()
  let offered = Json.parse(File.read(Env.get("OFFER", ""))?)?
  let raw = Json.encode(Json.object_get(offered, "snapshot")?)
  let patch = Json.object_get(offered, "patch")?
  let base = PatchBase { project_id: run.project_id, run: run.run_id,
    revision: Option.map(String.to_int(Env.get("EXPECTED", "")), fn head -> "#{head}" end), snapshot: raw }
  let proposed = apply_dashboard_suggestion(base, patch)?
  let snapshot = validate(pool, run, proposed.snapshot, false)?
  let scope = read_candidate_query_scope(pool, run.org_id, run.project_id)?
  let editor = DashboardSuggestionActor { project_id: run.project_id, org_id: run.org_id, user_id: Env.get("OWNER", "") }
  accept_dashboard_suggestion(pool, editor, Env.get("SUGGESTION", ""), String.to_int(Env.get("EXPECTED", "")),
    DashboardSuggestionAcceptance { registry_epoch: scope.registry_snapshot, deletion_epoch: scope.deletion_epoch,
      snapshot: snapshot, changes: proposed.changes })
end

fn run() -> Json!String do
  let pool = Pool.open(Env.get("DB", ""), 1, 2, 2000)?
  let result = if Env.get("COMMAND", "") == "accept" do accept(pool) else publish(pool) end
  Pool.close(pool)
  result
end

fn main() do
  case run() do
    Ok(value) -> println(Json.encode(value))
    Err(reason) -> println(Json.encode(json { error: reason }))
  end
end
