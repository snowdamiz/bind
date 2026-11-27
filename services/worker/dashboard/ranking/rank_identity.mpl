from ArchetypeInput import AuthorizedEvent, EntityLink
from CandidatePayload import Candidate
from RankingQuery import (
  QueryIdentity, array_items, member, query_identity, query_members, ranking_value_text, read_query_value, source_events
)
from RecordJson import JsonValue

pub type CandidateKey do
  Key(String)
end deriving(Eq, Json)

pub fn candidate_key(candidate :: Candidate) -> CandidateKey do
  CandidateKey.Key(candidate.key)
end

pub fn key_string(key :: CandidateKey) -> String do
  case key do
    Key(value) -> value
  end
end

pub struct ItemIdentity do
  key :: Option<CandidateKey>
  archetype :: Option<String>
  primitive :: String
  event_id :: Option<String>
  primary_field_id :: Option<String>
  query :: Option<QueryIdentity>
end

pub fn primary_event(query :: List<(String, JsonValue)>) -> Option<String> do
  case ranking_value_text(member(query, "kind")) do
    Some("funnel") ->
      case array_items(member(query, "steps")) do
        first :: _ -> ranking_value_text(read_query_value(first, "event"))
        [] -> None
      end
    Some("retention") -> ranking_value_text(read_query_value(member(query, "cohort"), "event"))
    _ ->
      case source_events(member(query, "source")) do
        [event] -> Some(event)
        _ -> None
      end
  end
end

type EntityRole do
  Actor
  Account
end

fn entity_role(archetype :: String) -> Option<EntityRole> do
  case archetype do
    "signups" | "activation_funnel" | "retention" | "active_users" | "feature_usage" | "feature_breakdown" -> Some(Actor)
    "account_activity" | "active_accounts" | "top_accounts" -> Some(Account)
    _ -> None
  end
end

pub fn entity_link(archetype :: String, event :: AuthorizedEvent) -> Option<EntityLink> do
  case entity_role(archetype) do
    Some(Actor) -> event.actor_link
    Some(Account) -> event.account_link
    None -> None
  end
end

pub fn uses_entity(archetype :: String) -> Bool do
  Option.is_some(entity_role(archetype))
end

fn registry_field(value :: JsonValue) -> Bool do
  case ranking_value_text(value) do
    Some(field) -> String.starts_with(field, "fld_")
    None -> false
  end
end

fn primary_field(query :: List<(String, JsonValue)>, archetype :: String,
  event :: Option<AuthorizedEvent>) -> Option<String> do
  let measures = array_items(member(query, "measures"))
  let groups = array_items(member(query, "group_by"))
  let fields = [member(query, "field")] ++ List.map(measures, fn measure -> read_query_value(measure, "field") end) ++ groups
  case List.find(fields, registry_field) do
    Some(field) -> ranking_value_text(field)
    None ->
      let role_binding = Option.and_then(event, fn value -> entity_link(archetype, value) end)
      Option.map(role_binding, fn binding -> binding.field_id end)
  end
end

fn find_event(events :: List<AuthorizedEvent>, event_id :: String) -> Option<AuthorizedEvent> do
  List.find(events, fn event -> event.id == event_id end)
end

pub fn identity_from_query(query :: List<(String, JsonValue)>, key :: Option<CandidateKey>,
  archetype :: Option<String>, primitive :: String, event :: Option<AuthorizedEvent>) -> ItemIdentity!String do
  let fingerprint = query_identity(query)?
  Ok(ItemIdentity { key: key, archetype: archetype, primitive: primitive,
    event_id: primary_event(query), primary_field_id: primary_field(query, Option.unwrap_or(archetype, ""), event),
    query: Some(fingerprint) })
end

## Call with the current item's validated IR and persisted provenance, if present.
pub fn visible_identity(query :: Option<Json>, key :: Option<CandidateKey>, archetype :: Option<String>,
  primitive :: String, events :: List<AuthorizedEvent>) -> ItemIdentity!String do
  case query do
    None -> Ok(ItemIdentity { key: key, archetype: archetype, primitive: primitive,
      event_id: None, primary_field_id: None, query: None })
    Some(ir) ->
      let decoded = query_members(ir)?
      let event = Option.and_then(primary_event(decoded), fn id -> find_event(events, id) end)
      identity_from_query(decoded, key, archetype, primitive, event)
  end
end

fn same_query(a :: ItemIdentity, b :: ItemIdentity) -> Bool do
  case (a.query, b.query) do
    (Some(left), Some(right)) -> left.query_hash == right.query_hash
    _ -> false
  end
end

pub fn similarity(a :: ItemIdentity, b :: ItemIdentity) -> Float do
  if same_query(a, b) do
    return 1.0
  end
  let same_event = Option.is_some(a.event_id) && a.event_id == b.event_id
  if same_event && Option.is_some(a.archetype) && a.archetype == b.archetype
    && a.primary_field_id == b.primary_field_id do
    0.8
  else if same_event && a.primitive == b.primitive do
    0.5
  else
    0.0
  end
end

fn tile_chart_pair(a :: ItemIdentity, b :: ItemIdentity) -> Bool do
  let pair = (a.primitive == "metric_tile" && b.primitive == "timeseries")
    || (a.primitive == "timeseries" && b.primitive == "metric_tile")
  if !pair do
    return false
  end
  case (a.query, b.query) do
    (Some(left), Some(right)) ->
      Option.is_some(left.measure_hash) && left.measure_hash == right.measure_hash
    _ -> false
  end
end

pub fn duplicates(a :: ItemIdentity, b :: ItemIdentity) -> Bool do
  let same_choice = Option.is_some(a.key) && a.key == b.key && a.primitive == b.primitive
  same_choice || (similarity(a, b) >= 0.8 && !tile_chart_pair(a, b))
end
