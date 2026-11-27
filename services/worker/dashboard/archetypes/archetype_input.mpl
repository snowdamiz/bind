pub type FieldSemantic do
  Money
  Duration
  Count
  Bytes
  Ratio
  GeoCountry
  Version
  Flag
  HttpMethod
  HttpStatus
  UrlPath
  ErrorType
  ErrorMessage
  Other
  Unknown
end deriving(Eq, Json)

pub type FieldKind do
  Integer
  Decimal
  Text
  Boolean
  Unsupported
end deriving(Eq, Json)

pub struct FieldStats do
  null_rate :: Option<Float>
  distinct_values :: Option<Int>
  non_null_values :: Option<Int>
end deriving(Json)

pub struct AuthorizedField do
  id :: String
  name :: String
  semantic :: FieldSemantic
  kind :: FieldKind
  unit :: Option<String>
  grouping_allowed :: Bool
  stats_7d :: Option<FieldStats>
end deriving(Json)

pub struct EntityLink do
  entity_id :: String
  field_id :: String
  present_rows_7d :: Option<Int>
end deriving(Json)

## Distinct actors observed for this event, measured from their first event.
pub struct ActorActivity do
  first_actors :: Int
  reached_actors :: Int
  median_seconds_from_first :: Option<Int>
end deriving(Json)

pub struct AuthorizedEvent do
  id :: String
  name :: String
  severity :: Option<Int>
  fields :: List<AuthorizedField>
  actor_link :: Option<EntityLink>
  account_link :: Option<EntityLink>
  events_7d :: Option<Int>
  actor_activity :: Option<ActorActivity>
end deriving(Json)

pub struct ActorHistory do
  days :: Int
  distinct_actors :: Int
end deriving(Json)

pub struct ReleaseVolume do
  release :: String
  records_14d :: Int
end deriving(Json)

## The adapter supplies one authorized project's active IDs, unique within each
## registry kind. Role links are the approved bindings across the query's parser
## eras. Names are registry display names and grouping_allowed follows the
## caller's field policy. All observations share a cutoff. Actor activity and
## actor history use the same population for first-event shares.
pub struct ArchetypeInput do
  events :: List<AuthorizedEvent>
  actor_history :: Option<ActorHistory>
  error_records :: Option<Int>
  release_volume :: List<ReleaseVolume>
end deriving(Json)
