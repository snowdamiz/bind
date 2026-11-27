from CandidatePayload import Candidate
from DashboardNegativeSignals import read_dashboard_negative_signals
from DashboardPatches import AppliedPatch, PatchSuggestion, compile_dashboard_suggestion
from DashboardRanking import RankedCandidate, SuppressionTarget
from DashboardRuns import DashboardRunRef
from DashboardSuggestions import DashboardSuggestionOffer
from PatchEvidence import CurrentAdmission, PatchBase, PatchEvidence
from PatchSnapshot import PatchLayout, by_id, same_value, value_text
from PatchTypes import PatchOperation, PlannerResponse
from RankIdentity import candidate_key
from RankingQuery import read_query_value
from RecordJson import parse_json_value

pub fn refresh_patch_evidence(conn :: borrow PgConn, run :: DashboardRunRef, plan :: PlannerResponse,
  evidence :: PatchEvidence) -> PatchEvidence!String do
  let signals = read_dashboard_negative_signals(conn, run.org_id, run.project_id)?
  let choices = List.flat_map(plan.ops, fn op ->
    case op do
      AddItem(_, choice, _, _) | ReplaceItem(_, choice, _) -> [choice]
      AddNote(_, _, bindings) -> List.map(bindings, fn binding -> binding.candidate end)
      _ -> []
    end
  end)
  # The reader has already filtered by the database clock, including subsecond expiry.
  let blocked = for choice in choices when List.any(signals.suppressions, fn signal ->
    case signal.target do
      CandidateSuppression(key) -> candidate_key(choice.ranked.candidate) == key
      ArchetypeSuppression(archetype) -> choice.ranked.candidate.archetype == archetype
    end
  end) do
    candidate_key(choice.ranked.candidate)
  end
  let candidates = List.filter(evidence.candidates, fn admission -> !List.contains(blocked, admission.key) end)
  Ok(%{evidence | candidates: candidates, suppressed_renames: signals.suppressed_renames})
end

## Preserve exact execution evidence for candidate items already present in the
## effective head, including fields used by a deferred page filter.
pub fn rebase_offer_evidence(evidence :: PatchEvidence, layout :: PatchLayout,
  changes :: List<AppliedPatch>) -> PatchEvidence do
  let added = List.flat_map(changes, fn change ->
    case (change.item, change.candidate) do
      (Some(id), Some(key)) ->
        case by_id(layout.items, id) do
          Some(item) ->
            let matches = List.filter(evidence.candidates, fn row ->
              row.key == key && row.primitive == value_text(item, "primitive") &&
                case parse_json_value(Json.encode(row.query)) do
                  Ok(query) -> same_value(query, read_query_value(item, "query"))
                  Err(_) -> false
                end
            end)
            case matches do
              [row] -> [CurrentAdmission { item: id, query: row.query, fields: row.fields,
                group_fields: row.group_fields, options: [] }]
              _ -> []
            end
          None -> []
        end
      _ -> []
    end
  end)
  let refreshed = Set.from_list(List.map(added, fn row -> row.item end))
  let current = List.filter(evidence.current, fn row -> !Set.contains(refreshed, row.item) end)
  %{evidence | current: current ++ added}
end

pub fn compile_publication_offers(base :: PatchBase, evidence :: PatchEvidence,
  suggestions :: List<PatchSuggestion>) -> (List<DashboardSuggestionOffer>, List<Json>) do
  let (offers, rejected) = List.reduce(suggestions, ([], []), fn((offers, rejected), suggestion) do
    # The store takes at most ten offers in plan priority.
    if List.length(offers) == 10 do
      let indices = List.map(suggestion.patches, fn patch -> patch.index end)
      return (offers, [json { indices: indices, reason: "offer_limit" }] ++ rejected)
    end
    case compile_dashboard_suggestion(base, suggestion, evidence) do
      Ok(offer) ->
        let stored = DashboardSuggestionOffer { patch: offer.patch, candidate_keys: offer.candidate_keys,
          reason: offer.reason, score: offer.score }
        let result = ([stored] ++ offers, rejected)
        result
      Err(reason) ->
        let indices = List.map(suggestion.patches, fn patch -> patch.index end)
        let result = (offers, [json { indices: indices, reason: reason }] ++ rejected)
        result
    end
  end)
  (List.reverse(offers), List.reverse(rejected))
end
