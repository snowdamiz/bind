from ArchetypeInput import ArchetypeInput, AuthorizedEvent, AuthorizedField, FieldKind, FieldSemantic
from Archetypes import generate_candidates
from CandidatePayload import Candidate, array
from DashboardNegativeSignals import read_dashboard_negative_signals
from DashboardPatches import DropReason, assemble_dashboard_patches
from DashboardRanking import RankingInput, Suppression, SuppressionTarget, rank_candidates
from DashboardRuns import DashboardChangeBudget
from PatchEvidence import PatchBase, PatchEvidence
from PatchTypes import PageRef, PatchOperation, PatchText, PlannerResponse, ScopeChoices, TextTarget
from RankIdentity import key_string

fn signal_json(signal :: Suppression) -> Json do
  let (kind, target) = case signal.target do
    CandidateSuppression(key) -> ("candidate", key_string(key))
    ArchetypeSuppression(id) -> ("archetype", id)
  end
  let deadline = case signal.expires_at do
    Some(seconds) -> "#{seconds}"
    None -> ""
  end
  json { kind: kind, target: target, expiry: deadline }
end

fn ranking_probe(suppressions :: List<Suppression>) -> List<String> do
  let now = Option.unwrap_or(String.to_int(Env.get("NOW", "")), 0)
  let method = AuthorizedField { id: "fld_Method", name: "method", semantic: FieldSemantic.HttpMethod,
    kind: FieldKind.Text, unit: None, grouping_allowed: true, stats_7d: None }
  let event = AuthorizedEvent { id: "evt_Request", name: "Request", severity: None, fields: [method],
    actor_link: None, account_link: None, events_7d: Some(9900), actor_activity: None }
  let fixture = ArchetypeInput { events: [event], actor_history: None, error_records: None, release_volume: [] }
  let candidates = List.filter(generate_candidates(fixture), fn candidate -> candidate.archetype == "throughput" end)
  let key = Env.get("PROBE_KEY", "")
  let probed = List.map(candidates, fn candidate -> %{candidate | key: key} end)
  let input = RankingInput { now: now, profile: None, events: [event],
    last_seen_by_event: Map.from_list([(event.id, now)]),
    project_events_7d: Some(9900), project_last_seen: Some(now), usage_by_archetype: Map.new(),
    suppressions: suppressions, visible: [] }
  List.map(rank_candidates(probed, input), fn row -> row.candidate.key end)
end

fn rename_probe(renames :: List<(String, String)>, title :: String) -> Bool!String do
  let snapshot = """
    {"spec_version":1,"pages":[{"id":"pg_Orders","title":"Orders","icon":"overview",
      "ownership":{"origin":"agent","pinned":false,"user_modified":[]},"sections":[]}],"items":[]}
    """
  let base = PatchBase { project_id: 1, run: "run_Fixture", revision: Some("1"), snapshot: snapshot }
  let target = TextTarget.PageTitle(PageRef.CurrentPage("pg_Orders"))
  let rename = PatchOperation.SetText(target, PatchText { title: title, description: None })
  let response = PlannerResponse { run: base.run, base_revision: base.revision, ops: [rename], dropped: [] }
  let evidence = PatchEvidence { candidates: [], current: [], retirements: Map.new(), events: [],
    suppressed_renames: renames, scope: ScopeChoices { env: [], services: [], release: [] }, now: 0 }
  let assembled = assemble_dashboard_patches(base, response, DashboardChangeBudget.AddAndEdit(4, 1, 3, 3), evidence)?
  Ok(List.any(assembled.dropped, fn dropped ->
    case dropped.reason do
      SuppressedRename -> true
      _ -> false
    end
  end))
end

fn exercise(pool :: PoolHandle) -> Json!String do
  let project = Option.ok_or(String.to_int(Env.get("PROJECT", "1")), "project missing")?
  let signals = Repo.transaction(pool, fn(conn :: borrow PgConn) ->
    read_dashboard_negative_signals(conn, Env.get("ORG", ""), project) end)?
  let renames = List.map(signals.suppressed_renames, fn((id, title)) -> json { id: id, title: title } end)
  let blocked = rename_probe(signals.suppressed_renames, Env.get("TITLE", "Order activity"))?
  Ok(json { ranking: array(List.map(signals.suppressions, signal_json)), renames: array(renames),
    ranked_keys: ranking_probe(signals.suppressions), rename_blocked: blocked })
end

fn main() do
  let answer = case Pool.open(Env.get("DB", ""), 1, 1, 5000) do
    Ok(pool) ->
      let result = exercise(pool)
      Pool.close(pool)
      result
    Err(reason) -> Err(reason)
  end
  case answer do
    Ok(output) -> println(Json.encode(output))
    Err(reason) -> panic(reason)
  end
end
