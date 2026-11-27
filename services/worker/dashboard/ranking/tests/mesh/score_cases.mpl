from ArchetypeInput import EntityLink, FieldSemantic
from CandidatePayload import json_literal
from DashboardRanking import (
  ArchetypeUsage, RankingProfile, ScoreReasons, Suppression, SuppressionTarget, publish_minimum,
  rank_candidates, suggest_minimum
)
from RankIdentity import candidate_key, duplicates, similarity
from RankingFixture import check, close, event, field, find_candidate, generate, identity, input, now, view

pub fn verify_score() -> Unit do
  let money = field("fld_Amount", "amount", FieldSemantic.Money, 0.05, 20)
  let actor_field = field("fld_Actor", "actor", FieldSemantic.Other, 0.03, 100)
  let account = field("fld_Account", "account", FieldSemantic.Other, 0.1, 50)
  let flag = field("fld_Format", "format", FieldSemantic.Flag, 0.25, 2)
  let paid = event("evt_Paid", [money, actor_field, account, flag], 9_999)
  let bound = %{paid | actor_link: Some(EntityLink { entity_id: "ent_Actor", field_id: actor_field.id, present_rows_7d: Some(3_333) }),
    account_link: Some(EntityLink { entity_id: "ent_Account", field_id: account.id, present_rows_7d: Some(6_666) }) }
  let events = [bound]
  let candidates = generate(events)
  let fixture = input(events)
  let baseline = rank_candidates(candidates, fixture)
  let average = view(baseline, "order_value")
  close(average.reasons.relevance, 0.8, "catalog relevance")
  close(average.reasons.volume, 0.8, "base ten volume")
  close(average.reasons.health, 0.95, "money field health")
  close(average.reasons.coverage, 0.5, "no entity baseline")
  close(average.reasons.novelty, 1.0, "blank dashboard novelty")
  close(average.reasons.usage, 0.5, "usage baseline")
  close(average.score, 0.8, "weighted score")
  let observed = %{fixture | usage_by_archetype: Map.from_list([("order_value",
    ArchetypeUsage { pins: 4, last_view_at: Some(now() - 14 * 86_400 + 1), deletions: 1 })]),
    profile: Some(RankingProfile { app_kind: "api_service", business_model: "transactional" }),
    project_events_7d: Some(123), project_last_seen: Some(now()),
    last_seen_by_event: Map.from_list([(bound.id, now() - 86_400)])}
  let changed = rank_candidates(candidates, observed)
  let boosted = view(changed, "order_value")
  close(boosted.reasons.relevance, 0.92, "transactional profile boost")
  check(boosted.reasons.profile_boost, "boost reason recorded")
  close(boosted.reasons.health, 0.475, "24 hour freshness boundary")
  close(boosted.reasons.usage, 0.6, "capped pins, recent view and deletion")
  close(view(changed, "revenue_total").reasons.relevance, 1.0, "capped profile boost")
  close(view(changed, "error_rate").reasons.relevance, 0.805, "API boost for errors")
  close(view(changed, "error_rate").reasons.volume, 0.418684337032447, "project volume with nondecimal mantissa")
  close(view(changed, "ingestion_health").reasons.relevance, 0.4, "profile leaves ingestion unboosted")
  close(view(changed, "top_accounts").reasons.coverage, 2.0 / 3.0, "account link coverage")
  let flag_rows = List.filter(changed, fn row -> List.head(row.presentations).identity.primary_field_id == Some(flag.id) end)
  let feature = view(flag_rows, "feature_breakdown")
  close(feature.reasons.health, 0.1125, "two distinct values apply spread")
  close(feature.reasons.coverage, 1.0 / 3.0, "actor link coverage")
  let stale = %{observed | last_seen_by_event: Map.from_list([(bound.id, now() - 7 * 86_400)]),
    usage_by_archetype: Map.from_list([("order_value",
      ArchetypeUsage { pins: 1, last_view_at: Some(now() - 14 * 86_400), deletions: 0 })])}
  let old = view(rank_candidates(candidates, stale), "order_value")
  close(old.reasons.health, 0.0, "seven day freshness boundary")
  close(old.reasons.usage, 0.65, "14 day view boundary and one pin")
  let no_stats = %{bound | fields: [%{money | stats_7d: None}]}
  let missing = view(rank_candidates(candidates, input([no_stats])), "order_value")
  close(missing.reasons.health, 0.0, "missing field statistics")
  let refund = %{bound | fields: [%{money | name: "refund"}, actor_field, account, flag]}
  let refund_view = view(rank_candidates(generate([refund]), %{observed | events: [refund]}), "revenue_total")
  close(refund_view.reasons.base_relevance, 0.4, "catalog outflow relevance override")
  close(refund_view.reasons.relevance, 0.46, "profile multiplies catalog override")
  let reasons = Json.encode(ScoreReasons.to_json(boosted.reasons))
  check(!String.contains(reasons, "evt_") && !String.contains(reasons, "fld_") &&
    !String.contains(reasons, "amount"), "score reasons contain only factors")
  println("PASS score factors, app profile boosts, evidence boundaries and private-data-free reasons")
end

pub fn verify_cutoffs_and_suppression() -> Unit do
  let method = field("fld_Method", "method", FieldSemantic.HttpMethod, 0.0, 3)
  let request_event = event("evt_Request", [method], 0)
  let candidate = find_candidate(generate([request_event]), "throughput")
  let base = input([request_event])
  let zero_usage = Map.from_list([("throughput", ArchetypeUsage { pins: 0, last_view_at: None, deletions: 2 })])
  let low = %{base | last_seen_by_event: Map.new(), usage_by_archetype: zero_usage}
  let high = %{low | last_seen_by_event: Map.from_list([(request_event.id, now() - 86_400)])}
  check(view(rank_candidates([candidate], low), "throughput").score == suggest_minimum(), "exact suggest cutoff")
  check(view(rank_candidates([candidate], high), "throughput").score == publish_minimum(), "exact publish cutoff")
  let neighbor = identity(json_literal("""{"kind":"series","source":{"event":"evt_Request"},"time":{"range":"7d"},"measures":[{"name":"n","agg":"count"}]}"""),
    Some("other"), "timeseries", [request_event])
  let below = %{low | visible: [neighbor]}
  check(List.length(rank_candidates([candidate], below)) == 0, "below suggestion cutoff")
  let nomination = view(rank_candidates([candidate], %{base | visible: [neighbor]}), "throughput")
  close(nomination.reasons.novelty, 0.5, "novelty comes from visible same-event chart")
  let unrelated = find_candidate(generate([]), "ingestion_health")
  let all = [candidate, unrelated]
  let reverted = Suppression { target: SuppressionTarget.CandidateSuppression(candidate_key(candidate)), expires_at: None }
  let dismissed = %{reverted | expires_at: Some(now() + 1)}
  let archetype = Suppression { target: SuppressionTarget.ArchetypeSuppression("throughput"), expires_at: Some(now() + 1) }
  let suppressions = [reverted, dismissed, archetype]
  let blocked = for suppression in suppressions do
    let ranked = rank_candidates(all, %{base | suppressions: [suppression]})
    check(List.map(ranked, fn row -> row.candidate.key end) == [unrelated.key], "active suppression removes only target")
  end
  let _ = blocked
  let expired = %{dismissed | expires_at: Some(now())}
  check(List.length(rank_candidates(all, %{base | suppressions: [expired]})) == 2, "expiry is exclusive")
  let dependencies = rank_candidates(generate([]), base)
  check(!List.any(dependencies, fn row -> row.candidate.archetype == "unparsed_share" end), "missing IR is ineligible")
  let error = find_candidate(generate([]), "error_rate")
  let views = List.head(rank_candidates([error], base)).presentations
  check(List.map(views, fn row -> row.identity.primitive end) == ["metric_tile"], "presentation dependency is ineligible")
  println("PASS exact score cutoffs, additive novelty, dependency checks and active or expired suppressions")
end

pub fn verify_identity() -> Unit do
  let q1 = json_literal("""{"kind":"breakdown","source":{"event":"evt_Paid"},"group_by":["fld_Plan"],"measures":[{"name":"ratio","formula":"subtotal / total"},{"name":"subtotal","agg":"sum","field":"fld_Amount"},{"name":"total","agg":"count"}]}""")
  let q2 = json_literal("""{"measures":[{"formula":"n / n_all","name":"metric"},{"agg":"sum","field":"fld_Amount","name":"n","where":[]},{"agg":"count","name":"n_all"}],"sort":{"by":"metric","direction":"desc"},"group_by":["fld_Plan"],"time":{"range":"90d"},"other_bucket":false,"limit":50.0,"filters":[],"source":{"events":["evt_Paid"]},"kind":"breakdown"}""")
  let q3 = json_literal("""{"kind":"breakdown","source":{"event":"evt_Paid"},"group_by":["fld_Channel"],"measures":[{"name":"ratio","formula":"subtotal / total"},{"name":"subtotal","agg":"sum","field":"fld_Amount"},{"name":"total","agg":"count"}]}""")
  let q4 = json_literal("""{"kind":"breakdown","source":{"event":"evt_Paid"},"group_by":["fld_Plan"],"measures":[{"name":"ratio","formula":"total / subtotal"},{"name":"subtotal","agg":"sum","field":"fld_Amount"},{"name":"total","agg":"count"}]}""")
  let a = identity(q1, Some("revenue_by_dimension"), "bar", [])
  let b = identity(q2, Some("other"), "table", [])
  let c = identity(q3, Some("revenue_by_dimension"), "bar", [])
  let d = identity(q4, None, "table", [])
  close(similarity(a, b), 1.0, "canonical defaults, alias references, source and time range")
  close(similarity(a, c), 0.8, "same archetype, event and primary field")
  close(similarity(a, d), 0.0, "formula operand changes affect identity")
  check(duplicates(a, b) && duplicates(a, c) && !duplicates(a, d), "similarity threshold")
  let scalar = json_literal("""{"kind":"scalar","source":{"event":"evt_Paid"},"measures":[{"name":"headline","agg":"sum","field":"fld_Amount"}]}""")
  let trend = json_literal("""{"kind":"series","source":{"event":"evt_Paid"},"time":{"range":"30d","interval":"1d"},"measures":[{"name":"trend","agg":"sum","field":"fld_Amount"}]}""")
  let tile = identity(scalar, Some("revenue_total"), "metric_tile", [])
  let chart = identity(trend, Some("revenue_over_time"), "timeseries", [])
  let chart_as_tile = identity(trend, Some("order_value"), "metric_tile", [])
  let grouped = json_literal("""{"kind":"series","source":{"event":"evt_Paid"},"time":{"range":"30d"},"group_by":["fld_Plan"],"measures":[{"name":"trend","agg":"sum","field":"fld_Amount"}]}""")
  let chart_by_plan = identity(grouped, Some("revenue_total"), "timeseries", [])
  close(similarity(chart, chart_as_tile), 1.0, "same query across views")
  close(similarity(tile, chart_by_plan), 0.8, "grouped chart can still pair with a tile of the same measure")
  check(!duplicates(tile, chart) && !duplicates(chart, chart_as_tile), "same-measure tile and chart pair")
  check(!duplicates(tile, chart_by_plan), "grouped pair is exempt from semantic deduplication")
  println("PASS canonical query hash, semantic similarity and tile-chart pairing")
end
