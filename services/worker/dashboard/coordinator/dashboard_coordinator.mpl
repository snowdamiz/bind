from AcceptedPatchWire import read_suggestion_base
from ArchetypeInput import ArchetypeInput
from Archetypes import generate_candidates
from CandidatePayload import Candidate, CandidateQuery, Presentation, array
from CoordinatorHealth import CandidateProbe, FillReceipt, admissions, fill_candidates, filled_plan, probe_candidates, probe_drops, used_candidates
from CoordinatorInputs import (
  DashboardCoordinatorError, DashboardLoadBasis, DashboardObservations, LoadedDashboard,
  current_evidence, hash_text, load_dashboard, load_profile, permanent, planner_pages, query_scope, rank_input, read_base, retry
)
from DashboardCandidateExecution import CandidateExecutionBasis
from DashboardLiveValidation import compile_live_query, dashboard_save_dependencies
from DashboardPatches import assemble_dashboard_patches
from DashboardPlanner import PlannerCall, PlanningError, ScopedPlannerProfile, plan_dashboard, restore_dashboard_plan
from DashboardPublication import (
  DashboardPublicationReceipt, DashboardPublicationResult, ValidatedDashboardSnapshot, publish_dashboard_run, replay_dashboard_publication
)
from DashboardRanking import RankedCandidate, RankedPresentation, candidate_suppressed, rank_candidates
from DashboardRuns import (
  DashboardClaim, DashboardPublication, DashboardRunAttempt, DashboardRunRef, DashboardRunStage, DashboardTrigger,
  abandon_dashboard_run, admit_dashboard_run, checkpoint_dashboard_stage, claim_dashboard_run,
  lock_dashboard_publication, next_dashboard_stage, release_dashboard_attempt, renew_dashboard_attempt
)
from DashboardReferences import DashboardRegistry
from DashboardValidation import DashboardCompiledQuery, DashboardQueryLimits, DashboardRefreshBudget, DashboardValidationScope, validate_dashboard_snapshot
from DeletionJournal import read_project_deletions
from FirstEvents import FirstEventsAdmission, FirstStructuredEventsSignal, admit_first_structured_events
from Guard import GuardPolicy
from LlmTransport import TransportError
from Logs import ClickHouseLogReader
from PatchEvidence import PatchBase, PatchEvidence
from PatchSnapshot import read_layout, remove_member, same_value, write_layout
from PatchTypes import PlannerInput, PlannerResponse
from PlannerContext import prepare_planner
from ProfileOutput import ProfileOutput, decode_profile
from PublicationOffers import refresh_patch_evidence
from QueryExecution import QueryExecutor
from RankIdentity import ItemIdentity
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub struct DashboardPlannerPolicy do
  guard :: GuardPolicy
  endpoints :: List<String>
  reserved_nusd :: Int
end

pub struct DashboardCoordinator do
  pool :: PoolHandle
  executor :: QueryExecutor
  refresh :: DashboardRefreshBudget
  profile_repository :: Fun(DashboardRunRef) -> Option<Int>!DashboardCoordinatorError
  statistics_reader :: Fun(DashboardRunRef) -> Option<ClickHouseLogReader>!DashboardCoordinatorError
  observe :: Fun(DashboardLoadBasis) -> DashboardObservations!DashboardCoordinatorError
  planner_policy :: Fun(DashboardRunRef) -> DashboardPlannerPolicy!DashboardCoordinatorError
end

pub type DashboardRunTarget do
  ThroughArrange
  ThroughFill
  ThroughPublication
end

pub type DashboardRunProgress do
  Checkpointed
  Published(DashboardPublicationReceipt)
  AlreadyPublished(DashboardPublicationReceipt)
  Unavailable(String)
end

pub type DashboardRunSignal do
  FirstEvents
  Observed(DashboardTrigger)
end

pub fn admit_dashboard_signal(pool :: PoolHandle, run :: DashboardRunRef, signal :: DashboardRunSignal) -> String!DashboardCoordinatorError do
  case signal do
    FirstEvents ->
      case admit_first_structured_events(pool, run) do
        Ok(FirstEventsAdmitted(_)) -> Ok("admitted")
        Ok(FirstEventsReplay(_)) -> Ok("replay")
        Ok(FirstEventsUnavailable(status)) -> Ok(status)
        Err(reason) -> Err(Retry(reason))
      end
    Observed(trigger) -> retry(admit_dashboard_run(pool, run, trigger))
  end
end

fn renew(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> Unit!DashboardCoordinatorError do
  let status = retry(renew_dashboard_attempt(pool, attempt))?
  if status == "renewed" do Ok(()) else Err(Stopped(status)) end
end

fn checkpoint(pool :: PoolHandle, attempt :: DashboardRunAttempt, stage :: DashboardRunStage,
  output :: Json) -> DashboardRunAttempt!DashboardCoordinatorError do
  case retry(checkpoint_dashboard_stage(pool, attempt, stage, output))? do
    "checkpointed" | "replayed" when stage == DashboardRunStage.Profile ->
      let trigger = json { trigger: attempt.trigger, signal: attempt.signal }
      Ok(%{attempt | stages: [output, trigger]})
    "checkpointed" | "replayed" -> Ok(%{attempt | stages: attempt.stages ++ [output]})
    "out_of_order" | "invalid_evidence" | "checkpoint_conflict" ->
      Err(Permanent("dashboard checkpoint refused its evidence"))
    status -> Err(Stopped(status))
  end
end

fn member(attempt :: DashboardRunAttempt, index :: Int, key :: String) -> Json!DashboardCoordinatorError do
  permanent(Json.object_get(List.get(attempt.stages, index), key))
end

fn optional(value :: Json) -> Option<Json> do
  if Json.encode(value) == "null" do None else Some(value) end
end

fn read_profile(attempt :: DashboardRunAttempt) -> Option<ProfileOutput>!DashboardCoordinatorError do
  case optional(member(attempt, 0, "profile")?) do
    None -> Ok(None)
    Some(value) ->
      Result.map_err(Result.map(decode_profile(value), fn profile -> Some(profile) end),
        fn _ -> Permanent("invalid committed dashboard profile") end)
  end
end

fn read_load(attempt :: DashboardRunAttempt, base :: PatchBase) -> LoadedDashboard!DashboardCoordinatorError do
  let state = permanent(Json.as_string(member(attempt, 2, "observations")?))?
  let digest = permanent(Json.as_string(member(attempt, 2, "inputs_hash")?))?
  let loaded = permanent(LoadedDashboard.from_json(state))?
  if digest != hash_text(state) || loaded.base_hash != hash_text(base.snapshot) do
    return Err(Permanent("dashboard load receipt does not match its captured inputs"))
  end
  Ok(loaded)
end

fn compare_receipt(saved :: Json, recomputed :: Json) -> Unit!DashboardCoordinatorError do
  let previous = permanent(parse_json_value(Json.encode(saved)))?
  let current = permanent(parse_json_value(Json.encode(recomputed)))?
  if same_value(previous, current) do Ok(()) else Err(Permanent("dashboard stage receipt has drifted")) end
end

fn proposed(candidates :: List<Candidate>) -> Json do
  array(for row in candidates do
    let query = case row.query do
      CandidateQuery.Executable(query) -> Json.encode(query)
      _ -> ""
    end
    let views = array(for view in row.presentations when Option.is_none(view.dependency) do
      json { primitive: view.primitive, config: view.config, width: view.width, height: view.height }
    end)
    let inputs = json { archetype: row.archetype, bound_ids: row.bound_ids, title: row.title, reason: row.reason,
      page: row.page, relevance: row.relevance_percent, query: query, presentations: views }
    json { key: row.key, fingerprint: hash_text(Json.encode(inputs)) }
  end)
end

fn score_receipt(ranked :: List<RankedCandidate>) -> Json do
  array(for row in ranked do
    let views = array(for view in row.presentations do
      json { primitive: view.identity.primitive, score: view.score }
    end)
    json { key: row.candidate.key, presentations: views }
  end)
end

fn plan_limits(attempt :: DashboardRunAttempt) -> (Int, Int) do
  case (attempt.trigger, attempt.base_revision) do
    ("registry_break", _) -> (0, 0)
    ("schema_change", _) -> (3, 1)
    ("weekly_review", _) -> (4, 0)
    (_, None) -> (24, 4)
    _ -> (60, 8)
  end
end

fn planner_call(attempt :: DashboardRunAttempt, policy :: DashboardPlannerPolicy) -> PlannerCall do
  let (adds, pages) = plan_limits(attempt)
  PlannerCall { project_id: attempt.run.project_id, guard: policy.guard, fast_endpoints: policy.endpoints,
    reserved_nusd: policy.reserved_nusd, adds_this_run: adds, new_pages_this_run: pages }
end

fn arrange(deps :: DashboardCoordinator, attempt :: DashboardRunAttempt, input :: PlannerInput,
  profile :: Option<ProfileOutput>) -> Option<Json>!DashboardCoordinatorError do
  let policy = deps.planner_policy(attempt.run)?
  let config = planner_call(attempt, policy)
  let profile = Option.map(profile, fn value -> ScopedPlannerProfile { project_id: attempt.run.project_id, profile: value } end)
  renew(deps.pool, attempt)?
  case plan_dashboard(deps.pool, input, profile, config) do
    Ok(result) -> Ok(result.model_output)
    Err(PlannerOptedOut) | Err(PlanningTransportFailed(TransportError.DuplicateAttempt)) -> Ok(None)
    Err(InvalidPlanningInput(reason)) -> Err(Permanent(reason))
    Err(PlanningTransportFailed(TransportError.GuardBlocked(_))) -> Ok(None)
    Err(PlanningTransportFailed(TransportError.WirePreparationFailed(_))) -> Err(Permanent("invalid planner route"))
    Err(PlanningTransportFailed(_)) -> Err(Retry("dashboard planner transport unavailable"))
  end
end

fn execution_receipt(probes :: List<CandidateProbe>) -> Json do
  json { probes: Json.encode(probes), dropped: probe_drops(probes) }
end

fn read_execution(attempt :: DashboardRunAttempt) -> List<CandidateProbe>!DashboardCoordinatorError do
  let text = permanent(Json.as_string(member(attempt, 6, "probes")?))?
  let rows = permanent(Json.parse(text))?
  let count = permanent(Json.array_length(rows))?
  Ok(for index in 0..count do
    let entry = permanent(Json.array_get(rows, index))?
    permanent(CandidateProbe.from_json(Json.encode(entry)))?
  end)
end

fn publish(deps :: DashboardCoordinator, attempt :: DashboardRunAttempt, base :: PatchBase, basis :: CandidateExecutionBasis,
  plan :: PlannerResponse, evidence :: PatchEvidence) -> DashboardRunProgress!DashboardCoordinatorError do
  let (disposition, refreshed) = retry(Repo.transaction(deps.pool, fn(conn :: borrow PgConn) do
    let disposition = lock_dashboard_publication(conn, attempt)?
    case disposition do
      Apply(_) ->
        let evidence = refresh_patch_evidence(conn, attempt.run, plan, evidence)?
        Ok((disposition, evidence))
      _ -> Ok((disposition, evidence))
    end
  end))?
  let validation = case disposition do
    Blocked(status) -> return Err(Stopped(status))
    Suggest -> None
    Apply(budget) ->
      let assembly = permanent(assemble_dashboard_patches(base, plan, budget, refreshed))?
      if List.length(assembly.changes) == 0 do
        None
      else
        let snapshot = permanent(parse_json_value(assembly.snapshot))?
        let layout = permanent(read_layout(snapshot))?
        let raw = permanent(encode_json_value(write_layout(snapshot, %{layout |
          items: List.map(layout.items, fn item -> remove_member(item, "validation") end)})))?
        let deletion = retry(read_project_deletions(deps.pool, attempt.run.org_id, attempt.run.project_id))?
        if deletion.epoch != basis.scope.deletion_epoch do return Err(Stopped("deletion_changed")) end
        let shared = dashboard_save_dependencies(deps.pool, attempt.run.org_id, deletion.journal, basis.scope, Some(deps.executor))
        let validator = %{shared |
          compile: fn(_registry :: DashboardRegistry, query :: JsonValue, now_ns :: Int) do
            let (compiled, _) = compile_live_query(deps.pool, attempt.run.org_id, deletion.journal, query, now_ns, true)?
            Ok(compiled)
          end,
          execute: fn(query :: DashboardCompiledQuery, limits :: DashboardQueryLimits) do
            let status = renew_dashboard_attempt(deps.pool, attempt)?
            if status != "renewed" do return Err("dashboard validation lease stopped") end
            shared.execute(query, limits)
          end
        }
        let scope = DashboardValidationScope { project_id: base.project_id, now_ns: basis.cutoff_ns, agent: true, refresh: deps.refresh }
        let validated = validate_dashboard_snapshot(raw, scope, validator)
        renew(deps.pool, attempt)?
        let _ = query_scope(deps.pool, attempt, Some(basis.scope.registry_snapshot))?
        let checked = case validated do
          Ok(value) -> Some(ValidatedDashboardSnapshot { snapshot: value })
          Err(reason) ->
            case Repo.transaction(deps.pool, fn(conn :: borrow PgConn) -> lock_dashboard_publication(conn, attempt) end) do
              Ok(Suggest) -> None
              Ok(Blocked(status)) -> return Err(Stopped(status))
              Ok(Apply(_)) when String.starts_with(reason, "dashboard_validation_shape") -> return Err(Permanent(reason))
              _ -> return Err(Retry(reason))
            end
        end
        checked
      end
  end
  case publish_dashboard_run(deps.pool, attempt, basis.scope.registry_snapshot, base, plan, evidence, validation) do
    Ok(Committed(receipt)) -> Ok(Published(receipt))
    Ok(Replayed(receipt)) -> Ok(AlreadyPublished(receipt))
    Ok(PublicationBlocked(status)) -> Err(Stopped(status))
    Err(reason) -> Err(Retry(reason))
  end
end

type StageOutcome do
  Stored(DashboardRunAttempt)
  Terminal(DashboardRunProgress)
end

fn step(deps :: DashboardCoordinator, attempt :: DashboardRunAttempt, base :: PatchBase,
  stage :: Option<DashboardRunStage>) -> StageOutcome!DashboardCoordinatorError do
  let pool = deps.pool
  if stage == Some(DashboardRunStage.Profile) do
    let profile = load_profile(pool, attempt, deps.profile_repository(attempt.run)?)?
    let value = case profile do
      Some(profile) -> profile.to_json()
      None -> permanent(Json.parse("null"))?
    end
    return Ok(Stored(checkpoint(pool, attempt, DashboardRunStage.Profile, json { profile: value })?))
  end
  if stage == Some(DashboardRunStage.Load) do
    let loaded = load_dashboard(pool, attempt, base, deps.statistics_reader, deps.observe)?
    let wire = Json.encode(loaded)
    return Ok(Stored(checkpoint(pool, attempt, DashboardRunStage.Load, json { observations: wire, inputs_hash: hash_text(wire) })?))
  end

  let loaded = read_load(attempt, base)?
  let scope = query_scope(pool, attempt, Some(loaded.registry_epoch))?
  let profile = read_profile(attempt)?
  let ranking = rank_input(base, loaded, profile, attempt.cutoff_ns)?
  let generated = generate_candidates(loaded.observations.archetypes)
  let candidates = List.filter(generated, fn row -> !candidate_suppressed(row, ranking) end)
  let proposed = proposed(candidates)
  if stage == Some(DashboardRunStage.Propose) do
    return Ok(Stored(checkpoint(pool, attempt, DashboardRunStage.Propose, json { candidates: proposed })?))
  end
  compare_receipt(member(attempt, 3, "candidates")?, proposed)?
  let ranked = rank_candidates(candidates, ranking)
  let scores = score_receipt(ranked)
  if stage == Some(DashboardRunStage.Score) do
    return Ok(Stored(checkpoint(pool, attempt, DashboardRunStage.Score, json { scores: scores })?))
  end
  compare_receipt(member(attempt, 4, "scores")?, scores)?

  let (_, layout) = permanent(read_suggestion_base(base))?
  let events = loaded.observations.archetypes.events
  let current = permanent(current_evidence(layout, events))?
  let pages = permanent(planner_pages(layout, current))?
  let input = PlannerInput { run: attempt.run.run_id, base_revision: base.revision, ranked: ranked,
    offers: [], pages: pages, scope: loaded.observations.scope }
  if stage == Some(DashboardRunStage.Arrange) do
    let reply = arrange(deps, attempt, input, profile)?
    let model_output = case reply do
      Some(value) -> value
      None -> permanent(Json.parse("null"))?
    end
    let _ = query_scope(pool, attempt, Some(loaded.registry_epoch))?
    return Ok(Stored(checkpoint(pool, attempt, DashboardRunStage.Arrange, json { model_output: model_output })?))
  end

  let output = optional(member(attempt, 5, "model_output")?)
  let (adds, pages) = plan_limits(attempt)
  let plan = permanent(restore_dashboard_plan(input, adds, pages, output))?
  let ctx = permanent(prepare_planner(input))?
  let basis = CandidateExecutionBasis { org_id: attempt.run.org_id, scope: scope, cutoff_ns: attempt.cutoff_ns }
  let keep_lease = fn -> renew(pool, attempt) end
  if stage == Some(DashboardRunStage.Execute) do
    let probes = probe_candidates(pool, deps.executor, basis, used_candidates(plan), keep_lease)?
    return Ok(Stored(checkpoint(pool, attempt, DashboardRunStage.Execute, execution_receipt(probes))?))
  end

  let executed = read_execution(attempt)?
  if List.map(executed, fn row -> row.candidate end) != List.map(used_candidates(plan), fn row -> row.id end) do
    return Err(Permanent("dashboard execution receipt does not match the selected candidates"))
  end
  if stage == Some(DashboardRunStage.Fill) do
    let blank_fallback = base.revision == None && (output == None || List.length(executed) > 0)
    let filled = fill_candidates(pool, deps.executor, basis, ctx, plan, executed, blank_fallback, keep_lease)?
    let evidence = json { fill: Json.encode(filled), dropped: probe_drops(filled.probes) }
    return Ok(Stored(checkpoint(pool, attempt, DashboardRunStage.Fill, evidence)?))
  end

  let wire = permanent(Json.as_string(member(attempt, 7, "fill")?))?
  let filled = permanent(FillReceipt.from_json(wire))?
  let plan = permanent(filled_plan(ctx, plan, filled))?
  let candidates = admissions(ctx, executed ++ filled.probes)?
  let evidence = PatchEvidence { candidates: candidates, current: current, retirements: loaded.observations.retirements,
    suppressed_renames: [], events: events, scope: loaded.observations.scope, now: attempt.cutoff_ns / 1000000000 }
  Ok(Terminal(publish(deps, attempt, base, basis, plan, evidence)?))
end

fn target_stage(target :: DashboardRunTarget) -> Int do
  case target do
    ThroughArrange -> 6
    ThroughFill -> 8
    ThroughPublication -> 9
  end
end

fn attempt_run(deps :: DashboardCoordinator, attempt :: DashboardRunAttempt,
  base :: PatchBase, target :: DashboardRunTarget) -> DashboardRunProgress!DashboardCoordinatorError do
  let count = List.length(attempt.stages)
  if count >= target_stage(target) do
    let status = retry(release_dashboard_attempt(deps.pool, attempt))?
    if status != "released" do return Err(Stopped(status)) end
    return Ok(Checkpointed)
  end
  if count == 1 || count > 8 do return Err(Permanent("invalid dashboard checkpoint order")) end
  renew(deps.pool, attempt)?
  case step(deps, attempt, base, next_dashboard_stage(attempt))? do
    Stored(updated) -> attempt_run(deps, updated, base, target)
    Terminal(progress) -> Ok(progress)
  end
end

fn finish_attempt(deps :: DashboardCoordinator, attempt :: DashboardRunAttempt,
  result :: DashboardRunProgress!DashboardCoordinatorError) -> DashboardRunProgress!DashboardCoordinatorError do
  case result do
    Ok(progress) -> Ok(progress)
    Err(Retry(reason)) ->
      let status = retry(release_dashboard_attempt(deps.pool, attempt))?
      if status != "released" do return Err(Stopped(status)) end
      Err(Retry(reason))
    Err(error) ->
      let _ = retry(abandon_dashboard_run(deps.pool, attempt))?
      Err(error)
  end
end

## Advance a due run to the requested Jobs boundary using its committed stage receipts.
pub fn coordinate_dashboard_run(deps :: DashboardCoordinator, run :: DashboardRunRef,
  target :: DashboardRunTarget) -> DashboardRunProgress!DashboardCoordinatorError do
  case claim_dashboard_run(deps.pool, run) do
    Err(reason) -> Err(Retry(reason))
    Ok(DashboardClaim.Unavailable("finished")) ->
      case replay_dashboard_publication(deps.pool, run) do
        Ok(Replayed(receipt)) -> Ok(AlreadyPublished(receipt))
        Ok(PublicationBlocked(status)) -> Ok(DashboardRunProgress.Unavailable(status))
        Ok(_) -> Err(Permanent("unexpected dashboard publication replay"))
        Err(reason) -> Err(Retry(reason))
      end
    Ok(DashboardClaim.Unavailable(status)) -> Ok(DashboardRunProgress.Unavailable(status))
    Ok(Claimed(attempt)) ->
      let result = case read_base(deps.pool, attempt) do
        Ok(base) -> attempt_run(deps, attempt, base, target)
        Err(error) -> Err(error)
      end
      finish_attempt(deps, attempt, result)
  end
end
