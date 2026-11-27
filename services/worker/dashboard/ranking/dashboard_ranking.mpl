from ArchetypeInput import AuthorizedEvent
from CandidatePayload import Candidate, CandidateQuery, compare_ids
from RankIdentity import (
  CandidateKey, ItemIdentity, candidate_key, duplicates, entity_link,
  identity_from_query, primary_event, similarity, uses_entity
)
from RankingQuery import query_members

pub struct RankingProfile do
  app_kind :: String
  business_model :: String
end

pub struct ArchetypeUsage do
  pins :: Int
  last_view_at :: Option<Int>
  deletions :: Int
end deriving(Json)

pub type SuppressionTarget do
  CandidateSuppression(CandidateKey)
  ArchetypeSuppression(String)
end deriving(Json)

pub struct Suppression do
  target :: SuppressionTarget
  expires_at :: Option<Int>
end deriving(Json)

## Timestamps are Unix seconds at the snapshot cutoff.
pub struct RankingInput do
  now :: Int
  profile :: Option<RankingProfile>
  events :: List<AuthorizedEvent>
  last_seen_by_event :: Map<String, Int>
  project_events_7d :: Option<Int>
  project_last_seen :: Option<Int>
  usage_by_archetype :: Map<String, ArchetypeUsage>
  suppressions :: List<Suppression>
  visible :: List<ItemIdentity>
end

pub struct ScoreReasons do
  base_relevance :: Float
  profile_boost :: Bool
  relevance :: Float
  volume :: Float
  health :: Float
  coverage :: Float
  novelty :: Float
  usage :: Float
end deriving(Json)

pub struct RankedPresentation do
  identity :: ItemIdentity
  score :: Float
  reasons :: ScoreReasons
end

pub struct RankedCandidate do
  candidate :: Candidate
  presentations :: List<RankedPresentation>
end

pub fn suggest_minimum() -> Float = 0.35
pub fn publish_minimum() -> Float = 0.45

fn unit(value :: Float) -> Float do
  if value > 1.0 do 1.0 else if value >= 0.0 do value else 0.0 end
end

fn profile_favors(archetype :: String, profile :: RankingProfile) -> Bool do
  let commerce = List.contains(["transactional", "subscription"], profile.business_model)
  let revenue = List.contains(["revenue_total", "revenue_over_time", "order_value",
    "order_value_distribution", "revenue_by_dimension", "top_accounts"], archetype)
  let technical = List.contains(["api_service", "developer_tool"], profile.app_kind)
  let reliability = List.contains(["latency_percentiles", "latency_by_route", "error_rate",
    "top_errors", "recent_errors", "release_comparison"], archetype)
  (commerce && revenue) || (technical && reliability)
end

fn log_mantissa(value :: Float) -> Float do
  if value > 1.5 do
    return 0.6931471805599453 + log_mantissa(value / 2.0)
  end
  # After range reduction, the atanh series converges with |ratio| <= 0.2.
  let ratio = (value - 1.0) / (value + 1.0)
  let square = ratio * ratio
  let (_, sum) = List.reduce(Range.to_list(0..12), (ratio, 0.0), fn((term, sum), n) do
    (term * square, sum + term / Int.to_float(2 * n + 1))
  end)
  2.0 * sum
end

fn log10(value :: Float) -> Float do
  if value >= 10.0 do
    1.0 + log10(value / 10.0)
  else
    log_mantissa(value) / 2.302585092994046
  end
end

fn volume(events :: Int) -> Float do
  if events <= 0 do
    0.0
  else if events >= 100_000 do
    1.0
  else
    unit(log10(1.0 + Int.to_float(events)) / 5.0)
  end
end

fn within(now :: Int, timestamp :: Option<Int>, duration :: Int) -> Bool do
  case timestamp do
    Some(at) -> at >= 0 && at <= now && now - at < duration
    None -> false
  end
end

fn freshness(now :: Int, last_seen :: Option<Int>) -> Float do
  if within(now, last_seen, 86_400) do
    1.0
  else if within(now, last_seen, 7 * 86_400) do
    0.5
  else
    0.0
  end
end

fn health(event :: Option<AuthorizedEvent>, field_id :: Option<String>, fresh :: Float) -> Float do
  case field_id do
    None -> fresh
    Some(id) ->
      let field = Option.and_then(event, fn bound ->
        List.find(bound.fields, fn field -> field.id == id end)
      end)
      case Option.and_then(field, fn value -> value.stats_7d end) do
        None -> 0.0
        Some(stats) ->
          let null_rate = unit(Option.unwrap_or(stats.null_rate, 1.0))
          let spread = if Option.unwrap_or(stats.distinct_values, 0) >= 3 do 1.0 else 0.3 end
          (1.0 - null_rate) * spread * fresh
      end
  end
end

fn coverage(archetype :: String, event :: Option<AuthorizedEvent>, events :: Int) -> Float do
  if !uses_entity(archetype) do
    return 0.5
  end
  if events <= 0 do
    return 0.0
  end
  let role_binding = Option.and_then(event, fn bound -> entity_link(archetype, bound) end)
  let rows = Option.unwrap_or(Option.and_then(role_binding, fn binding -> binding.present_rows_7d end), 0)
  unit(Int.to_float(rows) / Int.to_float(events))
end

fn usage(archetype :: String, input :: RankingInput) -> Float do
  if !Map.has_key(input.usage_by_archetype, archetype) do
    return 0.5
  end
  let signals = Map.get(input.usage_by_archetype, archetype)
  if signals.deletions >= 3 do
    return 0.0
  end
  let pins = if signals.pins >= 2 do 30 else if signals.pins == 1 do 15 else 0 end
  let view = if within(input.now, signals.last_view_at, 14 * 86_400) do 10 else 0 end
  let deletions = if signals.deletions > 0 do 30 * signals.deletions else 0 end
  unit(Int.to_float(50 + pins + view - deletions) / 100.0)
end

pub fn candidate_suppressed(candidate :: Candidate, input :: RankingInput) -> Bool do
  let key = candidate_key(candidate)
  List.any(input.suppressions, fn(suppression) do
    let active = case suppression.expires_at do
      None -> true
      Some(deadline) -> deadline > input.now
    end
    active && case suppression.target do
      CandidateSuppression(blocked) -> key == blocked
      ArchetypeSuppression(blocked) -> candidate.archetype == blocked
    end
  end)
end

fn compare_score(a :: Float, b :: Float) -> Int do
  if a > b do -1 else if a < b do 1 else 0 end
end

fn compare_presentations(a :: RankedPresentation, b :: RankedPresentation) -> Int do
  let order = compare_score(a.score, b.score)
  if order != 0 do order else compare_ids(a.identity.primitive, b.identity.primitive) end
end

fn score_presentation(base :: ScoreReasons, identity :: ItemIdentity, visible :: List<ItemIdentity>) -> RankedPresentation do
  let highest = List.reduce(visible, 0.0, fn(high, item) do
    let match_score = similarity(identity, item)
    if match_score > high do match_score else high end
  end)
  let r = %{base | novelty: 1.0 - highest}
  let points = 30.0 * r.relevance + 15.0 * r.volume + 20.0 * r.health
    + 10.0 * r.coverage + 15.0 * r.novelty + 10.0 * r.usage
  RankedPresentation { identity: identity, score: points / 100.0, reasons: r }
end

fn score_candidate(candidate :: Candidate, input :: RankingInput,
  events :: Map<String, AuthorizedEvent>) -> List<RankedCandidate> do
  if candidate_suppressed(candidate, input) do
    return []
  end
  let query = case candidate.query do
    CandidateQuery.Executable(ir) -> ir
    _ -> return []
  end
  let parsed = case query_members(query) do
    Ok(value) -> value
    Err(_) -> return []
  end
  let event = case primary_event(parsed) do
    Some(id) when Map.has_key(events, id) -> Some(Map.get(events, id))
    Some(_) -> return []
    None -> None
  end
  let (count, seen) = case event do
    Some(bound) ->
      let last_seen = if Map.has_key(input.last_seen_by_event, bound.id) do
        Some(Map.get(input.last_seen_by_event, bound.id))
      else
        None
      end
      (Option.unwrap_or(bound.events_7d, 0), last_seen)
    None -> (Option.unwrap_or(input.project_events_7d, 0), input.project_last_seen)
  end
  let base = unit(Int.to_float(candidate.relevance_percent) / 100.0)
  let boosted = Option.unwrap_or(Option.map(input.profile, fn profile ->
    profile_favors(candidate.archetype, profile)
  end), false)
  let relevance = if boosted do unit(base * 1.15) else base end
  let fresh = freshness(input.now, seen)
  let basis = case identity_from_query(parsed, Some(candidate_key(candidate)), Some(candidate.archetype), "", event) do
    Ok(identity) -> identity
    Err(_) -> return []
  end
  let reasons = ScoreReasons { base_relevance: base, profile_boost: boosted, relevance: relevance,
    volume: volume(count), health: health(event, basis.primary_field_id, fresh),
    coverage: coverage(candidate.archetype, event, count), novelty: 1.0, usage: usage(candidate.archetype, input) }
  let scored = for presentation in candidate.presentations when Option.is_none(presentation.dependency) do
    let identity = %{basis | primitive: presentation.primitive}
    let view = score_presentation(reasons, identity, input.visible)
    if view.score >= suggest_minimum() && !List.any(input.visible, fn item -> duplicates(identity, item) end) do
      [view]
    else
      []
    end
  end
  let choices = List.sort(List.flatten(scored), compare_presentations)
  if List.length(choices) == 0 do
    []
  else
    [RankedCandidate { candidate: candidate, presentations: choices }]
  end
end

fn compare_candidates(a :: RankedCandidate, b :: RankedCandidate) -> Int do
  let order = compare_score(List.head(a.presentations).score, List.head(b.presentations).score)
  if order != 0 do order else compare_ids(a.candidate.key, b.candidate.key) end
end

## The planner gets up to 40 distinct ideas with their eligible presentations.
pub fn rank_candidates(candidates :: List<Candidate>, input :: RankingInput) -> List<RankedCandidate> do
  let events = Map.from_list(List.map(input.events, fn event -> (event.id, event) end))
  let scored = List.flat_map(candidates, fn candidate -> score_candidate(candidate, input, events) end)
  List.take(List.sort(scored, compare_candidates), 40)
end
