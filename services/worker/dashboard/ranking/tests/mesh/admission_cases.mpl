from ArchetypeInput import EntityLink, FieldSemantic
from CandidatePayload import compare_ids
from DashboardAdmission import (
  AdmissionBudget, ExecutionHealth, OpenSuggestion, ScoredAddition,
  VisibleItem, VisiblePage, VisibleSection, admit_additions, default_budget, visible_items
)
from DashboardRanking import ArchetypeUsage, Suppression, SuppressionTarget, rank_candidates
from DashboardRetirement import ItemOrigin, ItemOwnership
from RankIdentity import CandidateKey, ItemIdentity, candidate_key
from RankingFixture import check, event, field, find_candidate, generate, input, now, request

fn addition_keys(rows :: List<ScoredAddition>) -> List<CandidateKey> do
  List.map(rows, fn row -> row.request.key end)
end

fn ownership(origin :: ItemOrigin) -> ItemOwnership do
  ItemOwnership { origin: origin, pinned: false, user_modified: [] }
end

fn occupying_items(count :: Int, origin :: ItemOrigin) -> List<VisibleItem> do
  let item = ItemIdentity { key: None, archetype: None, primitive: "table",
    event_id: None, primary_field_id: None, query: None }
  for _ in 0..count do
    VisibleItem { identity: item, ownership: ownership(origin) }
  end
end

fn page(id :: String, section :: String, items :: List<VisibleItem>) -> VisiblePage do
  VisiblePage { id: id, sections: [VisibleSection { id: section, items: items }] }
end

fn oversized_budget() -> AdmissionBudget do
  AdmissionBudget { items_per_page: 1000, sections_per_page: 1000, tiles_per_section: 1000,
    pages_per_dashboard: 1000, agent_items_per_dashboard: 1000, suggestions_per_project: 1000,
    adds_this_run: 1000, new_pages_this_run: 1000 }
end

pub fn verify_budgets_and_order() -> Unit do
  let money = field("fld_Amount", "amount", FieldSemantic.Money, 0.0, 10)
  let events = for i in 0..45 do event("evt_Paid#{i}", [money], 100_000) end
  let candidates = generate(events)
  let input_snapshot = input(events)
  let charts = List.filter(candidates, fn candidate -> candidate.archetype == "revenue_over_time" end)
  let ranked = rank_candidates(charts, input_snapshot)
  let keys = List.map(ranked, fn row -> row.candidate.key end)
  let expected = List.take(List.sort(List.map(charts, fn candidate -> candidate.key end), compare_ids), 40)
  check(keys == expected, "40 candidate keys in stable score and key order")
  let reverse_ranked = rank_candidates(List.reverse(charts), %{input_snapshot | events: List.reverse(events)})
  check(List.map(reverse_ranked, fn row -> row.candidate.key end) == keys, "rank independent of input order")
  let requests = List.map(List.reverse(charts), fn row -> request(row, "timeseries", "page", "section") end)
  let caps = oversized_budget()
  let single_page = admit_additions(ranked, requests, [], [], caps, now())
  check(List.length(single_page.additions) == 12, "oversized budget still allows only 12 items per page")
  check(List.length(single_page.suggestions) == 10, "oversized budget still allows only 10 open suggestions")
  let first_suggestion = List.head(single_page.suggestions)
  check(first_suggestion.expires_at == now() + 30 * 86_400, "suggestions expire in 30 days")
  let sections = for (index, draft) in List.enumerate(requests) do %{draft | section: "section#{index}"} end
  let section_limit = admit_additions(ranked, sections, [], [], caps, now())
  check(List.length(section_limit.additions) == 4, "oversized budget still allows only four sections")
  let pages = for (index, draft) in List.enumerate(requests) do %{draft | page: "page#{index}"} end
  let page_limit = admit_additions(ranked, pages, [], [], caps, now())
  check(List.length(page_limit.additions) == 8, "oversized budget still allows only eight pages")
  let blank_budget = %{default_budget() | adds_this_run: 24, new_pages_this_run: 4}
  let blank_requests = for (index, draft) in List.enumerate(requests) do %{draft | page: "page#{index % 4}"} end
  let blank = admit_additions(ranked, blank_requests, [], [], blank_budget, now())
  let blank_pages = Set.from_list(List.map(blank.additions, fn row -> row.request.page end))
  check(List.length(blank.additions) == 24 && Set.size(blank_pages) == 4, "blank-slate run budget")
  let tiles = List.filter(candidates, fn candidate -> candidate.archetype == "revenue_total" end)
  let tile_ranks = rank_candidates(tiles, input_snapshot)
  let tile_requests = List.map(tiles, fn row -> request(row, "metric_tile", "page", "section") end)
  let tile_limit = admit_additions(tile_ranks, tile_requests, [], [], caps, now())
  check(List.length(tile_limit.additions) == 4, "oversized budget still allows only four tiles in a section")
  let agent_pages = for i in 0..5 do
    let count = if i == 4 do 11 else 12 end
    page("agent#{i}", "section", occupying_items(count, ItemOrigin.Agent))
  end
  let occupied = agent_pages ++ [page("user", "section", occupying_items(12, ItemOrigin.User))]
  let agent_limit = admit_additions(ranked, requests, occupied, [], caps, now())
  check(List.length(agent_limit.additions) == 1, "only agent-owned items count against the 60 item cap")
  let tiny = %{default_budget() | items_per_page: 1, sections_per_page: 1, tiles_per_section: 1,
    pages_per_dashboard: 1, agent_items_per_dashboard: 1, suggestions_per_project: 1,
    adds_this_run: 1, new_pages_this_run: 1}
  let chosen = admit_additions(ranked, requests, [], [], tiny, now())
  let winner = CandidateKey.Key(List.head(keys))
  check(addition_keys(chosen.additions) == [winner], "single slot goes to stable winning key")
  check(List.length(chosen.suggestions) == 1, "single suggestion slot")
  let reversed = admit_additions(reverse_ranked, List.reverse(requests), [], [], tiny, now())
  check(addition_keys(reversed.additions) == [winner], "winner independent of planner order")
  let top_two = List.take(keys, 2)
  let pair = admit_additions(ranked, requests, [], [], %{default_budget() | adds_this_run: 2}, now())
  let arrangement = List.reverse(List.map(top_two, fn key -> CandidateKey.Key(key) end))
  check(addition_keys(pair.additions) == arrangement, "surviving live changes keep planner order")
  let zero = %{tiny | adds_this_run: 0, suggestions_per_project: 0}
  let closed = admit_additions(ranked, requests, [], [], zero, now())
  check(List.length(closed.additions) == 0 && List.length(closed.suggestions) == 0, "zero budgets")
  let no_new = %{tiny | new_pages_this_run: 0}
  let missing_page = admit_additions(ranked, requests, [], [], no_new, now())
  let existing_page = admit_additions(ranked, requests, [page("page", "section", [])], [], no_new, now())
  check(List.length(missing_page.additions) == 0 && addition_keys(existing_page.additions) == [winner],
    "zero new pages allows additions to an existing section")
  let all_open = [OpenSuggestion { key: winner, expires_at: now() + 1 }]
  let full_inbox = admit_additions(ranked, requests, [], all_open, tiny, now())
  let expired = [%{List.head(all_open) | expires_at: now()}]
  let empty_inbox = admit_additions(ranked, requests, [], expired, tiny, now())
  check(List.length(full_inbox.suggestions) == 0 && List.length(empty_inbox.suggestions) == 1,
    "active suggestions occupy budget until exact expiry")
  let suggestion_only = %{tiny | adds_this_run: 0, suggestions_per_project: 2}
  let followups = admit_additions(ranked, requests, [], all_open, suggestion_only, now())
  check(List.length(followups.suggestions) == 1
    && List.head(followups.suggestions).addition.request.key != winner, "active suggestions block the same key")
  println("PASS hard layout caps, smallest budgets, suggestion capacity and stable admission order")
end

pub fn verify_live_threshold() -> Unit do
  let method = field("fld_Method", "method", FieldSemantic.HttpMethod, 0.0, 3)
  let request_event = event("evt_Request", [method], 0)
  let candidate = find_candidate(generate([request_event]), "throughput")
  let base = input([request_event])
  let low = %{base | last_seen_by_event: Map.new(), usage_by_archetype: Map.from_list([
    ("throughput", ArchetypeUsage { pins: 0, last_view_at: None, deletions: 2 })])}
  let high = %{low | last_seen_by_event: Map.from_list([(request_event.id, now() - 86_400)])}
  let draft = request(candidate, "timeseries", "page", "section")
  let at_suggest = admit_additions(rank_candidates([candidate], low), [draft], [], [], default_budget(), now())
  let at_publish = admit_additions(rank_candidates([candidate], high), [draft], [], [], default_budget(), now())
  check(List.length(at_suggest.additions) == 0 && List.length(at_suggest.suggestions) == 1, "inclusive .35 suggestion cutoff")
  check(List.length(at_publish.additions) == 1 && List.length(at_publish.suggestions) == 0, "inclusive .45 publication cutoff")
  let bad = [%{draft | health: ExecutionHealth.Unhealthy}, %{draft | primitive: "metric_tile"},
    %{draft | key: CandidateKey.Key("unlisted")}]
  let rejected = admit_additions(rank_candidates([candidate], high), bad, [], [], default_budget(), now())
  check(List.length(rejected.additions) == 0 && List.length(rejected.suggestions) == 0,
    "unhealthy, undeclared presentation and unknown key are ineligible")
  println("PASS live and suggested cutoffs, closed candidate choices and supplied execution health")
end

pub fn verify_dedup_and_replay() -> Unit do
  let country = field("fld_Country", "country", FieldSemantic.GeoCountry, 0.0, 10)
  let actor_field = field("fld_Actor", "actor", FieldSemantic.Other, 0.0, 150)
  let visit = event("evt_Visit", [country, actor_field], 99_999)
  let bound = %{visit | actor_link: Some(EntityLink {
    entity_id: "ent_Actor", field_id: actor_field.id, present_rows_7d: Some(99_999) }) }
  let visits = [bound]
  let catalog = generate(visits)
  let feature = find_candidate(catalog, "feature_breakdown")
  let generic = find_candidate(catalog, "generic_geo_country")
  let ranked = rank_candidates([generic, feature], input(visits))
  let drafts = [request(generic, "bar", "page", "section"), request(feature, "bar", "page", "section")]
  let first = admit_additions(ranked, drafts, [], [], default_budget(), now())
  check(addition_keys(first.additions) == [candidate_key(feature)] && List.length(first.suggestions) == 0,
    "higher scoring exact duplicate wins over the first planner choice")
  let generic_rank = List.head(List.filter(ranked, fn entry -> entry.candidate.key == generic.key end))
  let user_item = VisibleItem { identity: List.head(generic_rank.presentations).identity, ownership: ownership(ItemOrigin.User) }
  let protected = admit_additions(ranked, drafts, [page("page", "section", [user_item])], [], default_budget(), now())
  check(List.length(protected.additions) == 0 && List.length(protected.suggestions) == 0,
    "visible user-owned query wins over both proposed duplicates")

  let money = field("fld_Amount", "amount", FieldSemantic.Money, 0.0, 10)
  let event_a = event("evt_Paid", [money], 100_000)
  let event_b = event("evt_Retried", [money], 100_000)
  let events = [event_a, event_b]
  let remaining = generate(events)
  let paid = List.filter(remaining, fn candidate -> List.contains(candidate.bound_ids, event_a.id) end)
  let total = find_candidate(paid, "revenue_total")
  let trend = find_candidate(paid, "revenue_over_time")
  let reverted = find_candidate(List.filter(remaining, fn candidate -> List.contains(candidate.bound_ids, event_b.id) end),
    "revenue_total")
  let same_measure = [total, trend]
  let pair_drafts = [request(total, "metric_tile", "revenue", "overview"),
    request(trend, "timeseries", "revenue", "overview")]
  let start = input(events)
  let pair = admit_additions(rank_candidates(same_measure, start), pair_drafts, [], [], default_budget(), now())
  check(addition_keys(pair.additions) == [candidate_key(total), candidate_key(trend)], "revenue tile and chart coexist")
  let visible = for added in pair.additions do
    VisibleItem { identity: added.presentation.identity, ownership: ownership(ItemOrigin.Agent) }
  end
  let layout = [page("revenue", "overview", visible)]
  let visible_snapshot = %{start | visible: List.map(visible_items(layout), fn item -> item.identity end),
    suppressions: [Suppression { target: SuppressionTarget.CandidateSuppression(candidate_key(reverted)), expires_at: None }]}
  let later = same_measure ++ [reverted]
  let later_requests = pair_drafts ++ [request(reverted, "metric_tile", "revenue", "overview")]
  let lifted = rank_candidates(later, %{visible_snapshot | suppressions: []})
  let control = admit_additions(lifted, later_requests, layout, [], default_budget(), now())
  check(addition_keys(control.additions) == [candidate_key(reverted)], "reverted key would otherwise admit")
  let _ = for _ in 0..10 do
    let next = admit_additions(rank_candidates(later, visible_snapshot), later_requests, layout, [], default_budget(), now())
    check(List.length(next.additions) == 0 && List.length(next.suggestions) == 0, "unchanged replay admitted an item")
  end
  println("PASS duplicate precedence, tile-chart pairing and 10 unchanged iterations with zero additions")
end
