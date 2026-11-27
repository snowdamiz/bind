from Catalog.QueryCatalog import CatalogField, QueryCatalog, relation_fields
from Catalog.StorageHistory import EntityColumn, FieldSlot
from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot
from LogicalSql.Model import is_storage_name, short_identifier
from QueryRelation import QueryParameter, QueryWindow, ReadFieldType, RelationSource, compile_relation

pub struct LogicalFieldName do
  id :: String
  name :: String
end

pub struct LogicalEventName do
  id :: String
  storage_id :: U64
  name :: String
  fields :: List<LogicalFieldName>
end

pub struct LogicalSqlScope do
  catalog :: QueryCatalog
  events :: List<LogicalEventName>
  window :: QueryWindow
  visibility :: EventVisibilitySnapshot
  journal :: EventDeletionJournal
end

pub struct ViewName do
  name :: String
  event :: Option<LogicalEventName>
end

pub struct ViewPrelude do
  sql :: String
  parameters :: List<QueryParameter>
  tables :: List<String>
end

fn event_name(event :: LogicalEventName) -> String do
  Regex.replace(~r/[^a-z0-9_]/, String.to_lower(event.name), "_")
end

pub fn view_names(scope :: LogicalSqlScope) -> List<ViewName>!String do
  let project = scope.catalog.project_id
  if project < 1 || project > 4294967295 || scope.visibility.project_id != project
    || scope.journal.project_id != project || scope.window.from_ns >= scope.window.until_ns do
    return Err("logical SQL requires one authorized project and a nonempty read window")
  end
  let ids = List.map(scope.events, fn event -> event.id end)
  let storage_ids = List.map(scope.events, fn event -> event.storage_id end)
  let catalog_ids = Set.from_list(scope.catalog.event_ids)
  if List.length(ids) > 64 || List.length(ids) != Set.size(Set.from_list(ids))
    || List.length(ids) != Set.size(Set.from_list(storage_ids))
    || Set.from_list(storage_ids) != catalog_ids do
    return Err("logical SQL event names must match the authorized query catalog")
  end
  let bases = List.map(scope.events, event_name)
  let names = for event in scope.events do
    let base = event_name(event)
    if !Regex.is_match(~r/\Aevt_[A-Za-z0-9]{1,124}\z/, event.id)
      || !short_identifier(base) || Bytes.length(Bytes.from_utf8(base)) > 123 do
      return Err("invalid registry event name for logical SQL")
    end
    let collisions = List.filter(bases, fn name -> name == base end)
    let name = if base == "logs" || is_storage_name(base) || List.length(collisions) > 1 do
      let suffix = String.slice(event.id, String.length(event.id) - 4, String.length(event.id))
      "#{base}_#{suffix}"
    else
      base
    end
    ViewName { name: name, event: Some(event) }
  end
  if Set.size(Set.from_list(List.map(names, fn view -> view.name end))) != List.length(names) do
    return Err("logical SQL event view names collide after applying registry ID suffixes")
  end
  Ok([ViewName { name: "logs", event: None }] ++ names)
end

fn is_entity(slot :: FieldSlot) -> Bool do
  case slot do
    EntitySlot(_) -> true
    _ -> false
  end
end

fn entity_column(column :: EntityColumn) -> String do
  case column do
    ActorColumn -> "actor"
    AccountColumn -> "account"
  end
end

fn resolved_fields(catalog :: QueryCatalog, event :: LogicalEventName) -> List<(String, CatalogField)>!String do
  let registered = List.filter(catalog.fields, fn field -> field.event_id == event.storage_id end)
  let ids = List.map(event.fields, fn field -> field.id end)
  let names = List.map(event.fields, fn field -> field.name end)
  if List.length(ids) > 32 || List.length(ids) != Set.size(Set.from_list(ids))
    || List.length(names) != Set.size(Set.from_list(names))
    || Set.from_list(ids) != Set.from_list(List.map(registered, fn field -> field.id end))
    || List.length(registered) != List.length(ids) do
    return Err("logical SQL field names must match the event's resolved catalog fields")
  end
  let selected = for named in event.fields do
    if !short_identifier(named.name) || List.contains(["ts", "env", "service", "release", "severity"], named.name) do
      return Err("logical SQL field collides with a view column or is not a short identifier")
    end
    let field = Option.ok_or(List.find(registered, fn field -> field.id == named.id end),
      "missing resolved logical SQL field")?
    (named.name, field)
  end
  Ok(selected)
end

# Entity bindings need the same era checks as numbered and overflow slots.
# Add their projections inside the relation, where parser_version is available.
fn entity_projection(field :: CatalogField, index :: Int) -> Option<String>!String do
  let binding_keys = List.map(field.eras, fn era -> "#{U64.to_string(era.template_id)}/#{era.parser_version}" end)
  if List.length(field.eras) == 0 || List.length(field.eras) > 256
    || Set.size(Set.from_list(binding_keys)) != List.length(binding_keys) do
    return Err("invalid parser eras for logical SQL field")
  end
  let entity_eras = List.filter(field.eras, fn era -> is_entity(era.slot) end)
  if List.length(entity_eras) == 0 do
    return Ok(None)
  end
  case field.kind do
    ReadFieldType.TextField -> ()
    _ -> return Err("logical SQL entity field must be text")
  end
  let bindings = for era in entity_eras do
    if era.parser_version < 1 || era.parser_version > 4294967295 do
      return Err("invalid parser version for logical SQL entity field")
    end
    let column = case era.slot do
      EntitySlot(column) -> entity_column(column)
      _ -> return Err("missing entity column for logical SQL field")
    end
    "template_id = #{U64.to_string(era.template_id)} AND parser_version = #{era.parser_version}, #{column}"
  end
  Ok(Some("multiIf(#{String.join(bindings, ", ")}, CAST(NULL AS Nullable(String))) AS logical_entity_#{index}"))
end

fn add_entity_columns(sql :: String, projections :: List<String>) -> String!String do
  if List.length(projections) == 0 do
    return Ok(sql)
  end
  let source = "\nFROM bind.events\n"
  case String.split(sql, source) do
    [select, rest] -> Ok(select <> ", " <> String.join(projections, ", ") <> source <> rest)
    _ -> Err("logical SQL cannot locate the scoped event relation projection")
  end
end

fn event_prelude(scope :: LogicalSqlScope, view :: ViewName, event :: LogicalEventName) -> (String, List<QueryParameter>, String)!String do
  let fields = resolved_fields(scope.catalog, event)?
  let ordinary = for (_, field) in fields do
    %{field | eras: List.filter(field.eras, fn era -> !is_entity(era.slot) end)}
  end
  let stored = List.filter(ordinary, fn field -> List.length(field.eras) != 0 end)
  let slots = relation_fields(%{scope.catalog | fields: stored})?
  let relation = compile_relation(scope.catalog.project_id, scope.window,
    RelationSource.EventRows(scope.visibility, [event.storage_id]), scope.journal, slots)?
  let entity = for (index, (_, field)) in List.enumerate(fields) do
    entity_projection(field, index)?
  end
  let extra = List.flat_map(entity, fn item ->
    case item do
      Some(sql) -> [sql]
      None -> []
    end
  end)
  let source = add_entity_columns(relation.sql, extra)?
  let slot_index = Map.from_list(List.map(List.enumerate(stored), fn((index, field)) -> (field.id, index) end))
  let columns = for (index, (name, field)) in List.enumerate(fields) do
    let stored_value = if Map.has_key(slot_index, field.id) do
      "logical_source.f#{Map.get(slot_index, field.id)}"
    else
      ""
    end
    let value = case List.get(entity, index) do
      None -> stored_value
      Some(_) when stored_value == "" -> "logical_source.logical_entity_#{index}"
      Some(_) -> "coalesce(logical_source.logical_entity_#{index}, #{stored_value})"
    end
    "#{value} AS `#{name}`"
  end
  let select = String.join(["logical_source.ts", "logical_source.env", "logical_source.service",
    "logical_source.release", "logical_source.severity"] ++ columns, ", ")
  let sql = "`#{view.name}` AS (SELECT #{select} FROM (\n#{source}\n) AS logical_source)"
  Ok((sql, relation.parameters, "bind.events"))
end

fn log_prelude(scope :: LogicalSqlScope) -> (String, List<QueryParameter>, String)!String do
  let relation = compile_relation(scope.catalog.project_id, scope.window, RelationSource.LogRows, scope.journal, [])?
  let source = String.replace(relation.sql, "{read_", "{log_read_")
  let parameters = List.map(relation.parameters, fn param ->
    %{param | name: String.replace(param.name, "param_read_", "param_log_read_")}
  end)
  let sql = "logs AS (SELECT ts, env, service, release, severity, body FROM (\n#{source}\n))"
  Ok((sql, parameters, "bind.logs"))
end

pub fn compile_prelude(scope :: LogicalSqlScope, views :: List<ViewName>,
  referenced :: Set<String>) -> ViewPrelude!String do
  let selected = List.filter(views, fn view -> Set.contains(referenced, view.name) end)
  if List.length(selected) != Set.size(referenced) || List.length(selected) > 20 do
    return Err("logical SQL may reference up to 20 authorized views")
  end
  let entries = for view in selected do
    case view.event do
      Some(event) -> event_prelude(scope, view, event)?
      None -> log_prelude(scope)?
    end
  end
  let parameters = Map.from_list(List.flat_map(entries, fn((_, bindings, _)) ->
    List.map(bindings, fn param -> (param.name, param.value) end)
  end))
  Ok(ViewPrelude {
    sql: String.join(List.map(entries, fn((sql, _, _)) -> sql end), ",\n"),
    parameters: List.map(Map.to_list(parameters), fn((name, value)) -> QueryParameter { name: name, value: value } end),
    tables: List.map(entries, fn((_, _, table)) -> table end)
  })
end
