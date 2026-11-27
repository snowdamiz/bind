from CandidatePayload import Candidate, array, item_spec
from CoordinatorInputs import DashboardCoordinatorError, hash_text, permanent, retry
from DashboardAdmission import AdmissionBudget, ExecutionHealth, default_budget
from DashboardCandidateExecution import CandidateExecutionBasis, CandidateExecutionEvidence, CandidateExecutionRequest, execute_candidate_batch
from DashboardRanking import RankedCandidate, RankedPresentation
from PatchEvidence import CandidateAdmission
from PatchTypes import PatchOperation, PlannerCandidate, PlannerContext, PlannerResponse
from PlannerFallback import fallback_plan
from QueryExecution import QueryExecutor
from RankIdentity import candidate_key, duplicates

pub struct CandidateProbe do
  candidate :: String
  query_hash :: Option<String>
  failure :: Option<String>
  fields :: List<String>
  group_fields :: List<String>
end deriving(Json)

pub struct FillReceipt do
  probes :: List<CandidateProbe>
  replacements :: List<(Int, String)>
  ingestion :: Option<String>
end deriving(Json)

pub fn used_candidates(plan :: PlannerResponse) -> List<PlannerCandidate> do
  let chosen = List.flat_map(plan.ops, fn op ->
    case op do
      AddItem(_, choice, _, _) | ReplaceItem(_, choice, _) -> [choice]
      AddNote(_, _, bindings) -> List.map(bindings, fn binding -> binding.candidate end)
      _ -> []
    end
  end)
  List.reduce(chosen, [], fn(rows, choice) ->
    if List.any(rows, fn row -> row.id == choice.id end) do rows else rows ++ [choice] end
  end)
end

fn probe_failure(evidence :: CandidateExecutionEvidence) -> Option<String> do
  if evidence.health == ExecutionHealth.Healthy do return None end
  if List.contains(evidence.warnings, "query returned no display data") do return Some("no_data") end
  if List.contains(evidence.warnings, "query returned only zeros") do return Some("all_zero") end
  Some("candidate_failed_health_or_validation")
end

pub fn probe_candidates(pool :: PoolHandle, engine :: QueryExecutor, basis :: CandidateExecutionBasis,
  candidates :: List<PlannerCandidate>,
  renew :: Fun() -> Unit!DashboardCoordinatorError) -> List<CandidateProbe>!DashboardCoordinatorError do
  if List.length(candidates) == 0 do return Ok([]) end
  renew()?
  let wave = List.take(candidates, 8)
  let requests = List.map(wave, fn choice ->
    CandidateExecutionRequest { candidate: choice.ranked.candidate, primitive: choice.primitive } end)
  let batch = retry(execute_candidate_batch(pool, engine, basis, requests))?
  let results = for (choice, measured) in List.zip(wave, batch) do
    CandidateProbe { candidate: choice.id, query_hash: Option.map(measured.query, fn query -> hash_text(Json.encode(query)) end),
      failure: probe_failure(measured), fields: measured.fields, group_fields: measured.group_fields }
  end
  let rest = probe_candidates(pool, engine, basis, List.drop(candidates, 8), renew)?
  Ok(results ++ rest)
end

pub fn probe_drops(probes :: List<CandidateProbe>) -> Json do
  array(List.flat_map(probes, fn(row) do
    case row.failure do
      Some(reason) -> [json { candidate: row.candidate, reason: reason }]
      None -> []
    end
  end))
end

fn healthy(probes :: List<CandidateProbe>, id :: String) -> Bool do
  List.any(probes, fn row -> row.candidate == id && Option.is_none(row.failure) end)
end

fn find_candidate(ctx :: PlannerContext, id :: String) -> PlannerCandidate!String do
  Option.ok_or(List.find(ctx.candidates, fn row -> row.id == id end), "unknown committed dashboard candidate")
end

pub fn admissions(ctx :: PlannerContext, probes :: List<CandidateProbe>) -> List<CandidateAdmission>!DashboardCoordinatorError do
  let ids = List.map(probes, fn row -> row.candidate end)
  if List.length(ids) != Set.size(Set.from_list(ids)) do
    return Err(Permanent("duplicate committed dashboard candidate probe"))
  end
  Ok(for row in probes when Option.is_none(row.failure) do
    let resolved = permanent(find_candidate(ctx, row.candidate))?
    let item = permanent(Option.ok_or(item_spec(resolved.ranked.candidate, resolved.primitive,
      "itm_Execution", "run_Execution"), "missing committed candidate item"))?
    let query = permanent(Json.object_get(item, "query"))?
    if row.query_hash != Some(hash_text(Json.encode(query))) do
      return Err(Permanent("candidate query changed after execution"))
    end
    CandidateAdmission { key: candidate_key(resolved.ranked.candidate), primitive: resolved.primitive,
      query: query, health: ExecutionHealth.Healthy, fields: row.fields, group_fields: row.group_fields }
  end)
end

fn equivalent(left :: PlannerCandidate, right :: PlannerCandidate) -> Bool do
  duplicates(List.head(left.ranked.presentations).identity, List.head(right.ranked.presentations).identity)
end

pub fn fill_candidates(pool :: PoolHandle, engine :: QueryExecutor, basis :: CandidateExecutionBasis,
  ctx :: PlannerContext, plan :: PlannerResponse, executed :: List<CandidateProbe>,
  fallback_allowed :: Bool, renew :: Fun() -> Unit!DashboardCoordinatorError) -> FillReceipt!DashboardCoordinatorError do
  let chosen = used_candidates(plan)
  let missing = List.flatten(for (index, op) in List.enumerate(plan.ops) do
    case op do
      AddItem(_, row, _, _) when !healthy(executed, row.id) -> [(index, row)]
      _ -> []
    end
  end)
  let used = Set.from_list(List.map(chosen, fn row -> row.id end))
  let survivors = List.filter(chosen, fn row -> healthy(executed, row.id) end)
  let reserves = List.filter(ctx.candidates, fn row ->
    !Set.contains(used, row.id) && List.any(missing, fn((_, failed)) ->
      failed.ranked.candidate.page == row.ranked.candidate.page end)
      && !List.any(survivors, fn selected -> equivalent(row, selected) end)
  end)
  let measured = probe_candidates(pool, engine, basis, reserves, renew)?
  let (_, replacements) = List.reduce(missing, (survivors, []), fn((assigned, swaps), (index, failed)) ->
    case List.find(reserves, fn row ->
      row.ranked.candidate.page == failed.ranked.candidate.page && healthy(measured, row.id)
        && !List.any(assigned, fn selected -> selected.id == row.id || equivalent(row, selected) end)
    end) do
      Some(next) -> (assigned ++ [next], swaps ++ [(index, next.id)])
      None -> (assigned, swaps)
    end
  end)
  if !fallback_allowed || List.length(survivors) > 0 || List.length(replacements) > 0 do
    return Ok(FillReceipt { probes: measured, replacements: replacements, ingestion: None })
  end
  case List.find(ctx.candidates, fn row -> row.ranked.candidate.archetype == "ingestion_health" end) do
    None -> Ok(FillReceipt { probes: measured, replacements: replacements, ingestion: None })
    Some(row) ->
      let observed = executed ++ measured
      let added = if List.any(observed, fn probe -> probe.candidate == row.id end) do
        []
      else
        probe_candidates(pool, engine, basis, [row], renew)?
      end
      let ingestion = if healthy(observed ++ added, row.id) do Some(row.id) else None end
      Ok(FillReceipt { probes: measured ++ added, replacements: [], ingestion: ingestion })
  end
end

pub fn filled_plan(ctx :: PlannerContext, plan :: PlannerResponse, fill :: FillReceipt) -> PlannerResponse!String do
  case fill.ingestion do
    Some(id) ->
      let row = find_candidate(ctx, id)?
      if row.ranked.candidate.archetype != "ingestion_health" || List.length(ctx.pages) != 0 do
        return Err("invalid committed ingestion fallback")
      end
      let budget = default_budget()
      return fallback_plan(%{ctx | candidates: [row]}, %{budget | adds_this_run: 1, new_pages_this_run: 1})
    None -> ()
  end
  let replacements = Map.from_list(fill.replacements)
  let ops = for (index, op) in List.enumerate(plan.ops) do
    if !Map.has_key(replacements, index) do
      op
    else
      let row = find_candidate(ctx, Map.get(replacements, index))?
      case op do
        AddItem(section, prev, _, size) when prev.ranked.candidate.page == row.ranked.candidate.page ->
          AddItem(section, row, row.evidence.fallback, size)
        _ -> return Err("invalid committed dashboard replacement")
      end
    end
  end
  Ok(%{plan | ops: ops})
end
