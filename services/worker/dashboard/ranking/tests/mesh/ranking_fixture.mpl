from ArchetypeInput import ArchetypeInput, AuthorizedEvent, AuthorizedField, FieldKind, FieldSemantic, FieldStats
from Archetypes import generate_candidates
from CandidatePayload import Candidate
from DashboardAdmission import AddRequest, ExecutionHealth
from DashboardRanking import RankedCandidate, RankedPresentation, RankingInput
from RankIdentity import ItemIdentity, candidate_key, visible_identity

pub fn check(condition :: Bool, message :: String) -> Unit do
  if !condition do
    panic(message)
  end
end

pub fn close(actual :: Float, expected :: Float, message :: String) -> Unit do
  check(Math.abs(actual - expected) < 0.000000000001, "#{message}: expected #{expected}, got #{actual}")
end

pub fn now() -> Int = 1_800_000_000

pub fn field(id :: String, name :: String, semantic :: FieldSemantic, null_rate :: Float, distinct :: Int) -> AuthorizedField do
  AuthorizedField { id: id, name: name, semantic: semantic, kind: FieldKind.Decimal, unit: None,
    grouping_allowed: true, stats_7d: Some(FieldStats { null_rate: Some(null_rate),
      distinct_values: Some(distinct), non_null_values: Some(10_000) }) }
end

pub fn event(id :: String, fields :: List<AuthorizedField>, count :: Int) -> AuthorizedEvent do
  AuthorizedEvent { id: id, name: id, severity: None, fields: fields,
    actor_link: None, account_link: None, events_7d: Some(count), actor_activity: None }
end

pub fn generate(events :: List<AuthorizedEvent>) -> List<Candidate> do
  generate_candidates(ArchetypeInput { events: events, actor_history: None, error_records: Some(12),
    release_volume: [] })
end

pub fn input(events :: List<AuthorizedEvent>) -> RankingInput do
  RankingInput { now: now(), profile: None, events: events,
    last_seen_by_event: Map.from_list(List.map(events, fn bound -> (bound.id, now() - 300) end)),
    project_events_7d: Some(0), project_last_seen: None, usage_by_archetype: Map.new(),
    suppressions: [], visible: [] }
end

pub fn find_candidate(candidates :: List<Candidate>, archetype :: String) -> Candidate do
  case List.find(candidates, fn candidate -> candidate.archetype == archetype end) do
    Some(candidate) -> candidate
    None -> panic("fixture has no candidate for #{archetype}")
  end
end

pub fn view(rows :: List<RankedCandidate>, archetype :: String) -> RankedPresentation do
  case List.find(rows, fn row -> row.candidate.archetype == archetype end) do
    Some(row) -> List.head(row.presentations)
    None -> panic("fixture has no scored presentation for #{archetype}")
  end
end

pub fn identity(query :: Json, archetype :: Option<String>, primitive :: String,
  events :: List<AuthorizedEvent>) -> ItemIdentity do
  case visible_identity(Some(query), None, archetype, primitive, events) do
    Ok(item) -> item
    Err(reason) -> panic(reason)
  end
end

pub fn request(candidate :: Candidate, primitive :: String, page :: String, section :: String) -> AddRequest do
  AddRequest { key: candidate_key(candidate), primitive: primitive, page: page, section: section,
    health: ExecutionHealth.Healthy }
end
