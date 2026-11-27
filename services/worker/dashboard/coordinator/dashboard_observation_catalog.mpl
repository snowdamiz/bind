from CandidatePayload import compare_ids
from ArchetypeInput import AuthorizedEvent, AuthorizedField, EntityLink, FieldKind, FieldSemantic
from Catalog.StorageHistory import EntityColumn, FieldSlot, StorageEra, field_type, storage_eras
from QueryRelation import ReadFieldType

struct LiveParser do
  id :: String
  name :: String
  storage_id :: String
  template_id :: String
  version :: Int
end deriving(Row)

struct RegistryField do
  id :: String
  event_type_id :: String
  name :: String
  field_type :: String
  semantic :: String
  unit :: Option<String>
  pii_class :: String
  slot :: String
  entity_id :: Option<String>
end deriving(Row)

pub struct ObservationEvent do
  storage_id :: U64
  event :: AuthorizedEvent
  actor_eras :: List<StorageEra>
  account_eras :: List<StorageEra>
end

fn semantic(value :: String) -> FieldSemantic do
  case value do
    "money" -> FieldSemantic.Money
    "duration" -> FieldSemantic.Duration
    "count" -> FieldSemantic.Count
    "bytes" -> FieldSemantic.Bytes
    "ratio" -> FieldSemantic.Ratio
    "geo.country" -> FieldSemantic.GeoCountry
    "version" -> FieldSemantic.Version
    "flag" -> FieldSemantic.Flag
    "http.method" -> FieldSemantic.HttpMethod
    "http.status" -> FieldSemantic.HttpStatus
    "url.path" -> FieldSemantic.UrlPath
    "error.type" -> FieldSemantic.ErrorType
    "error.message" -> FieldSemantic.ErrorMessage
    "unknown" -> FieldSemantic.Unknown
    _ -> FieldSemantic.Other
  end
end

fn authorized_field(field :: RegistryField) -> AuthorizedField!String do
  let kind = case field_type(field.field_type)? do
    ReadFieldType.IntegerField -> FieldKind.Integer
    ReadFieldType.FloatField -> FieldKind.Decimal
    ReadFieldType.TextField -> FieldKind.Text
    ReadFieldType.BoolField -> FieldKind.Boolean
    _ -> FieldKind.Unsupported
  end
  Ok(AuthorizedField { id: field.id, name: field.name, semantic: semantic(field.semantic),
    kind: kind, unit: field.unit, grouping_allowed: field.pii_class == "none" && kind != FieldKind.Unsupported,
    stats_7d: None })
end

fn role(fields :: List<RegistryField>, eras :: List<StorageEra>,
  live :: List<StorageEra>, column :: EntityColumn, slot :: String) -> (Option<EntityLink>, List<StorageEra>) do
  let registered = List.filter(fields, fn field -> field.slot == slot end)
  let field = case registered do
    [field] -> field
    _ -> return (None, [])
  end
  let entity = case field.entity_id do
    Some(id) -> id
    None -> return (None, [])
  end
  let expected = FieldSlot.EntitySlot(column)
  let conflict = List.any(eras, fn era ->
    List.any(era.fields, fn entry ->
      case entry.slot do
        FieldSlot.EntitySlot(bound) ->
          (bound == column && entry.entity != entity) || (bound != column && entry.entity == entity)
        _ -> false
      end
    end) end)
  let has_live_binding = fn(era :: StorageEra) do
    List.any(era.fields, fn entry -> entry.id == field.id && entry.slot == expected && !entry.retired end)
  end
  if conflict || !List.any(live, has_live_binding) do
    return (None, [])
  end
  let bound_eras = List.filter(eras, fn era ->
    List.any(era.fields, fn entry -> entry.slot == expected && entry.entity == entity end)
  end)
  (Some(EntityLink { entity_id: entity, field_id: field.id, present_rows_7d: None }), bound_eras)
end

## Use the caller's scoped, repeatable-read registry snapshot.
pub fn read_observation_catalog(conn :: borrow PgConn, project :: Int, cutoff_ns :: Int) -> List<ObservationEvent>!String do
  let rows = Pg.query(conn, """
    SELECT e.id, left(e.name, 100) AS name, e.storage_id::text,
      t.storage_id::text AS template_id, p.version
    FROM public.registry_live_versions l
    JOIN public.registry_parser_specs p
      ON (p.project_id, p.template_id, p.version) = (l.project_id, l.template_id, l.parser_version)
    JOIN public.registry_templates t
      ON (t.project_id, t.id, t.event_type_id) = (p.project_id, p.template_id, p.event_type_id)
    JOIN public.registry_event_types e ON (e.project_id, e.id) = (p.project_id, p.event_type_id)
    WHERE e.project_id = $1::bigint AND e.project_id = public.event_visibility_project()
      AND t.status = 'active' AND p.spec->>'status' = 'active'
      AND (p.published_at IS NULL OR extract(epoch FROM p.published_at) * 1000000000 <= $2::bigint)
    ORDER BY e.id COLLATE "C", t.storage_id, p.version LIMIT 1025
    """, ["#{project}", "#{cutoff_ns}"])?
  if List.length(rows) > 1024 do return Err("dashboard catalog exceeds 1024 live parser eras") end
  let parsers = for row in rows do LiveParser.from_row(row)? end
  let ids = List.sort(Set.to_list(Set.from_list(List.map(parsers, fn parser -> parser.id end))), compare_ids)
  if List.length(ids) == 0 do return Ok([]) end
  let encoded = Json.encode(ids)
  let eras = storage_eras(conn, "#{project}", encoded)?
  let registered = Pg.query(conn, """
    SELECT id, event_type_id, left(name, 80) AS name, field_type, semantic, left(unit, 64) AS unit,
      pii_class, slot, entity_id
    FROM public.registry_fields
    WHERE project_id = $1::bigint AND project_id = public.event_visibility_project()
      AND retired_at IS NULL
      AND event_type_id IN (SELECT jsonb_array_elements_text($2::jsonb))
    ORDER BY id COLLATE "C" LIMIT 8193
    """, ["#{project}", encoded])?
  if List.length(registered) > 8192 do return Err("dashboard catalog exceeds 8192 active fields") end
  let fields = for row in registered do RegistryField.from_row(row)? end
  Ok(for id in ids do
    let versions = List.filter(parsers, fn parser -> parser.id == id end)
    let parser = List.head(versions)
    let event_eras = List.filter(eras, fn era -> era.event == id end)
    let live = List.filter(event_eras, fn era ->
      List.any(versions, fn version -> version.template_id == U64.to_string(era.template) && version.version == era.version end)
    end)
    let bound_ids = Set.from_list(List.flat_map(live, fn era -> List.map(era.fields, fn field -> field.id end) end))
    let active = List.filter(fields, fn field -> field.event_type_id == id && Set.contains(bound_ids, field.id) end)
    let authorized = for field in active do authorized_field(field)? end
    let (actor_binding, actor_eras) = role(active, event_eras, live, EntityColumn.ActorColumn, "actor")
    let (account, account_eras) = role(active, event_eras, live, EntityColumn.AccountColumn, "account")
    let event = AuthorizedEvent { id: id, name: parser.name, severity: None, fields: authorized,
      actor_link: actor_binding, account_link: account, events_7d: None, actor_activity: None }
    let storage_id = U64.parse(parser.storage_id)?
    ObservationEvent { storage_id: storage_id, event: event, actor_eras: actor_eras, account_eras: account_eras }
  end)
end
