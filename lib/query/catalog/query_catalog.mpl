from Catalog.StorageHistory import EntityColumn, FieldSlot, StorageEra, field_type, storage_eras
from FieldStatistics import StatisticsField
from QueryRelation import ParserFieldEra, ReadFieldSlot, ReadFieldType, ResolvedReadField

pub struct CatalogRequest do
  events :: List<String>
  templates :: List<String>
  fields :: List<String>
  entities :: List<String>
end

pub struct ResolvedQueryTemplate do
  id :: String
  storage_id :: U64
  event :: Option<String>
end

pub struct CatalogFieldEra do
  template_id :: U64
  parser_version :: Int
  slot :: FieldSlot
end

pub struct CatalogField do
  id :: String
  event_id :: U64
  kind :: ReadFieldType
  eras :: List<CatalogFieldEra>
end

pub struct CatalogEntity do
  id :: String
  column :: EntityColumn
end

pub struct CatalogEntityEvent do
  event_id :: U64
  column :: EntityColumn
end

pub type QueryEntityRef do
  Actor
  Account
  Registry(String)
end

pub struct QueryCatalog do
  project_id :: Int
  event_ids :: List<U64>
  templates :: List<ResolvedQueryTemplate>
  fields :: List<CatalogField>
  entities :: List<CatalogEntity>
end

pub struct StatisticsEvent do
  id :: String
  storage_id :: U64
  fields :: List<StatisticsField>
end

struct TemplateRow do
  id :: String
  storage_id :: String
  event_type_id :: Option<String>
  status :: String
end deriving(Row)

struct FieldRow do
  id :: String
  event_type_id :: String
  field_type :: String
  retired :: Bool
end deriving(Row)

fn check_ids(ids :: List<String>, prefix :: String, maximum :: Int) -> Unit!String do
  if List.length(ids) > maximum do
    return Err("query catalog accepts up to #{maximum} #{prefix} references")
  end
  for id in ids do
    if !String.starts_with(id, prefix <> "_")
      || !Regex.is_match(~r/\A(evt|tpl|fld|ent)_[A-Za-z0-9]+\z/, id)
      || Bytes.length(Bytes.from_utf8(id)) > 128 do
      return Err("invalid #{prefix} reference")
    end
  end
  Ok(())
end

fn encoded(ids :: List<String>) -> String do
  "[" <> String.join(List.map(ids, Json.encode_string), ",") <> "]"
end

fn lookup<T>(index :: Map<String, T>, id :: String) -> T!String do
  if !Map.has_key(index, id) do
    return Err("registry reference #{id} is unavailable in the authorized project")
  end
  Ok(Map.get(index, id))
end

fn read_events(conn :: borrow PgConn, project :: String, ids :: List<String>) -> Map<String, U64>!String do
  let rows = Pg.query(conn, """
    SELECT id, storage_id::text FROM public.registry_event_types
    WHERE project_id = $1::bigint AND id IN (SELECT jsonb_array_elements_text($2::jsonb))
    """, [project, encoded(ids)])?
  let pairs = for row in rows do
    (Map.get(row, "id"), U64.parse(Map.get(row, "storage_id"))?)
  end
  Ok(Map.from_list(pairs))
end

fn read_templates(conn :: borrow PgConn, project :: String,
  ids :: List<String>, events :: Map<String, U64>) -> List<ResolvedQueryTemplate>!String do
  if List.length(ids) == 0 do
    return Ok([])
  end
  let rows = Pg.query(conn, """
    SELECT id, storage_id::text, event_type_id, status FROM public.registry_templates
    WHERE project_id = $1::bigint AND id IN (SELECT jsonb_array_elements_text($2::jsonb))
    """, [project, encoded(ids)])?
  let entries = for row in rows do
    let template = TemplateRow.from_row(row)?
    (template.id, template)
  end
  let index = Map.from_list(entries)
  let templates = for id in ids do
    let row = lookup(index, id)?
    if row.status == "retired" do
      return Err("registry template #{id} is retired")
    end
    if Map.size(events) > 0 do
      let event = Option.ok_or(row.event_type_id, "template #{id} has no event type")?
      if !Map.has_key(events, event) do
        return Err("registry template #{id} is outside the selected event source")
      end
    end
    ResolvedQueryTemplate { id: id, storage_id: U64.parse(row.storage_id)?, event: row.event_type_id }
  end
  Ok(templates)
end

fn matching_field_eras(eras :: List<StorageEra>, event :: String, id :: String) -> List<CatalogFieldEra> do
  let matches = List.filter(eras, fn era -> era.event == event end)
  List.flat_map(matches, fn(era) do
    let fields = List.filter(era.fields, fn field -> field.id == id end)
    List.map(fields, fn field ->
      CatalogFieldEra { template_id: era.template, parser_version: era.version, slot: field.slot }
    end)
  end)
end

fn field_eras(eras :: List<StorageEra>, event :: String, id :: String) -> List<CatalogFieldEra>!String do
  let bindings = matching_field_eras(eras, event, id)
  if List.length(bindings) == 0 || List.length(bindings) > 256 do
    return Err("registry field #{id} requires 1 to 256 approved parser eras")
  end
  Ok(bindings)
end

fn read_fields(conn :: borrow PgConn, project :: String, ids :: List<String>,
  events :: Map<String, U64>) -> List<FieldRow>!String do
  if List.length(ids) == 0 do
    return Ok([])
  end
  let rows = Pg.query(conn, """
    SELECT id, event_type_id, field_type, retired_at IS NOT NULL AS retired FROM public.registry_fields
    WHERE project_id = $1::bigint AND id IN (SELECT jsonb_array_elements_text($2::jsonb))
    """, [project, encoded(ids)])?
  let entries = for row in rows do
    let field = FieldRow.from_row(row)?
    (field.id, field)
  end
  let index = Map.from_list(entries)
  let fields = for id in ids do
    let row = lookup(index, id)?
    if row.retired do
      return Err("registry field #{id} is retired")
    end
    if !Map.has_key(events, row.event_type_id) do
      return Err("registry field #{id} is outside the selected event source")
    end
    row
  end
  Ok(fields)
end

fn resolve_entity(id :: String, events :: List<String>, eras :: List<StorageEra>) -> CatalogEntity!String do
  let dimensions = List.flat_map(eras, fn era ->
    List.flat_map(era.fields, fn field ->
      case field.slot do
        EntitySlot(column) -> [(era.event, field.entity, column, field.retired)]
        _ -> []
      end
    end)
  end)
  let matches = List.filter(dimensions, fn ((_, entity, _, _)) -> entity == id end)
  let columns = Set.from_list(List.map(matches, fn ((_, _, column, _)) -> column end))
  let column = case Set.to_list(columns) do
    [only] -> only
    [] -> return Err("registry entity #{id} has no approved actor or account binding")
    _ -> return Err("registry entity #{id} has ambiguous actor and account bindings")
  end
  let active_events = Set.from_list(List.flat_map(matches, fn ((event, _, _, retired)) ->
    if retired do [] else [event] end
  end))
  if List.any(events, fn event -> !Set.contains(active_events, event) end) do
    return Err("registry entity #{id} needs a non-retired binding on every selected event")
  end
  if List.any(dimensions, fn ((_, entity, stored_column, _)) -> stored_column == column && entity != id end) do
    return Err("registry entity #{id} shares its column with another entity in the selected parser eras")
  end
  Ok(CatalogEntity { id: id, column: column })
end

fn check_entities(conn :: borrow PgConn, project :: String, ids :: List<String>) -> Unit!String do
  if List.length(ids) == 0 do
    return Ok(())
  end
  let rows = Pg.query(conn, """
    SELECT id FROM public.registry_entities
    WHERE project_id = $1::bigint AND id IN (SELECT jsonb_array_elements_text($2::jsonb))
    """, [project, encoded(ids)])?
  let registered = Set.from_list(List.map(rows, fn row -> Map.get(row, "id") end))
  for id in ids do
    if !Set.contains(registered, id) do
      return Err("registry reference #{id} is unavailable in the authorized project")
    end
  end
  Ok(())
end

fn set_catalog_scope(conn :: borrow PgConn, org_id :: String, project :: String) -> Unit!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)", [org_id, project])?
  Ok(())
end

fn check_catalog_scope(conn :: borrow PgConn, project :: String) -> Unit!String do
  let scope = Pg.query(conn, """
    SELECT 1 WHERE public.event_visibility_project() = $1::bigint
      AND row_security_active('public.registry_project_snapshots'::regclass)
    """, [project])?
  if List.length(scope) != 1 do
    return Err("query catalog requires matching organization and project scopes under RLS")
  end
  Ok(())
end

## Read within the caller's scoped, repeatable-read transaction.
pub fn read_scoped_query_catalog(conn :: borrow PgConn, project_id :: Int,
  refs :: CatalogRequest) -> QueryCatalog!String do
  if project_id < 1 || project_id > 4294967295 do
    return Err("authenticated project must be a positive UInt32")
  end
  check_ids(refs.events, "evt", 64)?
  check_ids(refs.templates, "tpl", 64)?
  check_ids(refs.fields, "fld", 32)?
  check_ids(refs.entities, "ent", 32)?
  if List.length(refs.events) == 0 && (List.length(refs.fields) != 0 || List.length(refs.entities) != 0) do
    return Err("registry fields and entities require a selected event source")
  end
  let project = "#{project_id}"
  check_catalog_scope(conn, project)?
  let events = read_events(conn, project, refs.events)?
  let event_ids = for id in refs.events do
    lookup(events, id)?
  end
  let templates = read_templates(conn, project, refs.templates, events)?
  let requested_fields = read_fields(conn, project, refs.fields, events)?
  check_entities(conn, project, refs.entities)?
  let events_with_bindings = if List.length(refs.entities) > 0 do
    refs.events
  else
    List.map(requested_fields, fn field -> field.event_type_id end)
  end
  let eras = if List.length(events_with_bindings) == 0 do
    []
  else
    storage_eras(conn, project, encoded(events_with_bindings))?
  end
  let fields = for row in requested_fields do
    CatalogField {
      id: row.id,
      event_id: Map.get(events, row.event_type_id),
      kind: field_type(row.field_type)?,
      eras: field_eras(eras, row.event_type_id, row.id)?
    }
  end
  let entities = for id in refs.entities do
    resolve_entity(id, refs.events, eras)?
  end
  Ok(QueryCatalog {
    project_id: project_id, event_ids: event_ids, templates: templates, fields: fields, entities: entities
  })
end

fn entity_in_slot(conn :: borrow PgConn,
  project :: String,
  events :: List<String>,
  slot :: String) -> String!String do
  let rows = Pg.query(conn, """
    SELECT event_type_id, entity_id FROM public.registry_fields
    WHERE project_id = $1::bigint AND event_type_id IN (SELECT jsonb_array_elements_text($2::jsonb))
      AND retired_at IS NULL AND slot = $3
    """, [project, encoded(events), slot])?
  let ids = Set.to_list(Set.from_list(List.map(rows, fn row -> Map.get(row, "entity_id") end)))
  let covered = Set.from_list(List.map(rows, fn row -> Map.get(row, "event_type_id") end))
  case ids do
    [entity] when entity != "" && Set.size(covered) == List.length(events) -> Ok(entity)
    _ -> Err("registry entity requires a shared #{slot} binding on every selected event")
  end
end

## Resolve one entity across the participating events, including its approved parser eras.
pub fn read_scoped_shared_query_entity(conn :: borrow PgConn,
  project_id :: Int,
  events :: List<String>,
  requested :: QueryEntityRef) -> CatalogEntity!String do
  if project_id < 1 || project_id > 4_294_967_295 || List.length(events) == 0 do
    return Err("registry entity requires an authorized project and selected events")
  end
  check_ids(events, "evt", 32)?
  let project = "#{project_id}"
  check_catalog_scope(conn, project)?
  let (id, expected) = case requested do
    QueryEntityRef.Actor -> (entity_in_slot(conn, project, events, "actor")?, Some(EntityColumn.ActorColumn))
    QueryEntityRef.Account -> (entity_in_slot(conn, project, events, "account")?, Some(EntityColumn.AccountColumn))
    QueryEntityRef.Registry(id) -> (id, None)
  end
  check_entities(conn, project, [id])?
  let binding = resolve_entity(id, events, storage_eras(conn, project, encoded(events))?)?
  case expected do
    Some(column) when column != binding.column ->
      Err("registry entity does not use the requested column in the approved parser eras")
    _ -> Ok(binding)
  end
end

pub fn read_shared_query_entity(pool :: PoolHandle, org_id :: String, project_id :: Int,
  events :: List<String>, requested :: QueryEntityRef) -> CatalogEntity!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    set_catalog_scope(conn, org_id, "#{project_id}")?
    read_scoped_shared_query_entity(conn, project_id, events, requested)
  end)
end

## A registry entity can occupy different columns across events. Each event
## must have a single unambiguous column across its approved parser eras.
pub fn read_scoped_registered_query_entity(conn :: borrow PgConn,
  project_id :: Int,
  events :: List<String>,
  id :: String) -> List<CatalogEntityEvent>!String do
  if project_id < 1 || project_id > 4_294_967_295 || List.length(events) == 0 do
    return Err("registry entity requires an authorized project and selected events")
  end
  check_ids(events, "evt", 64)?
  check_ids([id], "ent", 1)?
  let project = "#{project_id}"
  check_catalog_scope(conn, project)?
  check_entities(conn, project, [id])?
  let storage_ids = read_events(conn, project, events)?
  let eras = storage_eras(conn, project, encoded(events))?
  let bindings = for event in events do
    let event_id = lookup(storage_ids, event)?
    let selected = List.filter(eras, fn era -> era.event == event end)
    let binding = resolve_entity(id, [event], selected)?
    CatalogEntityEvent { event_id: event_id, column: binding.column }
  end
  Ok(bindings)
end

pub fn read_registered_query_entity(pool :: PoolHandle, org_id :: String, project_id :: Int,
  events :: List<String>, id :: String) -> List<CatalogEntityEvent>!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    set_catalog_scope(conn, org_id, "#{project_id}")?
    read_scoped_registered_query_entity(conn, project_id, events, id)
  end)
end

## Pass the organization and project from authorization.
pub fn read_query_catalog(pool :: PoolHandle, org_id :: String, project_id :: Int,
  refs :: CatalogRequest) -> QueryCatalog!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    set_catalog_scope(conn, org_id, "#{project_id}")?
    read_scoped_query_catalog(conn, project_id, refs)
  end)
end

## Adapt fields in request order to the relation compiler's f0, f1, ... inputs.
pub fn relation_fields(catalog :: QueryCatalog) -> List<ResolvedReadField>!String do
  Ok(List.map(catalog.fields, relation_field))
end

fn relation_field(field :: CatalogField) -> ResolvedReadField do
  let eras = for era in field.eras do
    let slot = case era.slot do
      NumberedSlot(index) -> ReadFieldSlot.FixedSlot(index)
      OverflowSlot -> ReadFieldSlot.ExtraSlot
      EntitySlot(ActorColumn) -> ReadFieldSlot.ActorSlot
      EntitySlot(AccountColumn) -> ReadFieldSlot.AccountSlot
    end
    ParserFieldEra { template_id: era.template_id, parser_version: era.parser_version, slot: slot }
  end
  ResolvedReadField { field_id: field.id, event_id: field.event_id, field_type: field.kind, eras: eras }
end

## Read the full live inventory in the caller's repeatable-read transaction.
## The stable field order binds aggregate aliases to the publication inventory.
pub fn read_statistics_catalog(conn :: borrow PgConn, project_id :: Int) -> List<StatisticsEvent>!String do
  let project = "#{project_id}"
  let events = Pg.query(conn, """
    SELECT id, storage_id::text FROM public.registry_event_types
    WHERE project_id = $1::bigint ORDER BY id COLLATE "C"
    """, [project])?
  let inventory = for event in events do
    let id = Map.get(event, "id")
    let storage_id = U64.parse(Map.get(event, "storage_id"))?
    let live = Pg.query(conn, """
      SELECT id, field_type, pii_class FROM public.registry_fields
      WHERE (project_id, event_type_id) = ($1::bigint, $2) AND retired_at IS NULL
      ORDER BY id COLLATE "C"
      """, [project, id])?
    let eras = if List.length(live) == 0 do [] else storage_eras(conn, project, encoded([id]))? end
    let fields = for row in live do
      let field_id = Map.get(row, "id")
      let field = relation_field(CatalogField {
        id: field_id,
        event_id: storage_id,
        kind: field_type(Map.get(row, "field_type"))?,
        eras: matching_field_eras(eras, id, field_id)
      })
      StatisticsField { field: field, include_top_values: Map.get(row, "pii_class") == "none" }
    end
    StatisticsEvent { id: id, storage_id: storage_id, fields: fields }
  end
  Ok(inventory)
end
