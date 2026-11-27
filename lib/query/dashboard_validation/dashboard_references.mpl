from QueryRelation import ReadFieldType
from RecordJson import JsonValue

pub struct DashboardEvent do
  storage_id :: U64
  retired :: Bool
  entity_roles :: Map<String, String>
end

pub struct DashboardField do
  event_id :: String
  field_type :: ReadFieldType
  retired :: Bool
end

pub struct DashboardRegistry do
  project_id :: Int
  events :: Map<String, DashboardEvent>
  fields :: Map<String, DashboardField>
  entities :: Set<String>
end

pub fn dashboard_member(value :: JsonValue, key :: String) -> JsonValue do
  case value do
    JsonObject(members) ->
      case List.find(members, fn ((name, _)) -> name == key end) do
        Some((_, child)) -> child
        None -> JsonNull
      end
    _ -> JsonNull
  end
end

pub fn dashboard_array(value :: JsonValue) -> List<JsonValue> do
  case value do
    JsonArray(values) -> values
    _ -> []
  end
end

pub fn string(value :: JsonValue) -> String do
  case value do
    JsonString(text) -> text
    _ -> ""
  end
end

fn strings(value :: JsonValue) -> List<String> do
  List.map(dashboard_array(value), string)
end

fn event_ids(value :: JsonValue) -> List<String> do
  case dashboard_member(value, "event") do
    JsonString(id) -> [id]
    _ -> strings(dashboard_member(value, "events"))
  end
end

fn check_event(registry :: DashboardRegistry, id :: String) -> Unit!String do
  if !Map.has_key(registry.events, id) do
    return Err("event #{id} is unknown in this project")
  end
  if Map.get(registry.events, id).retired do
    return Err("event #{id} is retired")
  end
  Ok(())
end

fn check_entity(registry :: DashboardRegistry, entity :: String) -> Unit!String do
  if String.starts_with(entity, "ent_") && !Set.contains(registry.entities, entity) do
    return Err("entity #{entity} is unknown or retired in this project")
  end
  Ok(())
end

fn check_field(registry :: DashboardRegistry, id :: String, events :: Option<List<String>>,
  numeric :: Bool) -> Unit!String do
  if !String.starts_with(id, "fld_") do
    return Ok(())
  end
  if !Map.has_key(registry.fields, id) do
    return Err("field #{id} is unknown in this project")
  end
  let field = Map.get(registry.fields, id)
  if field.retired do
    return Err("field #{id} is retired")
  end
  check_event(registry, field.event_id)?
  case events do
    Some(ids) when !List.contains(ids, field.event_id) ->
      return Err("field #{id} belongs to event #{field.event_id}, outside the query source")
    _ -> ()
  end
  let is_numeric = case field.field_type do
    ReadFieldType.IntegerField -> true
    ReadFieldType.FloatField -> true
    _ -> false
  end
  if numeric && !is_numeric do
    return Err("field #{id} must be numeric")
  end
  Ok(())
end

fn filter_value_matches(field_type :: ReadFieldType, value :: JsonValue) -> Bool do
  case (field_type, value) do
    (ReadFieldType.BoolField, JsonBool(_)) -> true
    (ReadFieldType.IntegerField, JsonNumber(_)) -> true
    (ReadFieldType.IntegerField, JsonString(text)) -> String.to_int(text) != None
    (ReadFieldType.FloatField, JsonNumber(_)) -> true
    (ReadFieldType.FloatField, JsonString(text)) -> String.to_float(text) != None
    (ReadFieldType.TimestampField, JsonNumber(_)) -> true
    (ReadFieldType.TimestampField, JsonString(_)) -> true
    (ReadFieldType.TextField, JsonString(_)) -> true
    (ReadFieldType.JsonField, JsonString(_)) -> true
    _ -> false
  end
end

fn check_filter(registry :: DashboardRegistry, filter :: JsonValue,
  events :: List<String>) -> Unit!String do
  let id = string(dashboard_member(filter, "field"))
  if !String.starts_with(id, "fld_") do
    return Ok(())
  end
  check_field(registry, id, Some(events), false)?
  let op = string(dashboard_member(filter, "op"))
  if op == "exists" do
    return Ok(())
  end
  let field = Map.get(registry.fields, id)
  let value = dashboard_member(filter, "value")
  let values = if op == "in" do dashboard_array(value) else [value] end
  let compatible = case (op, field.field_type) do
    ("contains", ReadFieldType.TextField) -> true
    ("contains", ReadFieldType.JsonField) -> true
    ("contains", _) -> false
    _ -> List.all(values, fn entry -> filter_value_matches(field.field_type, entry) end)
  end
  if compatible do Ok(()) else Err("filter value or operator does not match field #{id}") end
end

fn check_filters(registry :: DashboardRegistry, filters :: JsonValue,
  events :: List<String>) -> Unit!String do
  for filter in dashboard_array(filters) do
    check_filter(registry, filter, events)?
  end
  Ok(())
end

fn check_subject(registry :: DashboardRegistry, subject :: JsonValue,
  source :: List<String>) -> List<String>!String do
  let ids = event_ids(subject)
  for id in ids do
    check_event(registry, id)?
    if !List.contains(source, id) do
      return Err("event #{id} is outside the query source")
    end
  end
  let events = if List.length(ids) == 0 do source else ids end
  check_filters(registry, dashboard_member(subject, "where"), events)?
  Ok(events)
end

fn event_entity(event :: DashboardEvent, entity :: String) -> String do
  if Map.has_key(event.entity_roles, entity) do
    Map.get(event.entity_roles, entity)
  else if String.starts_with(entity, "ent_") && List.contains(Map.values(event.entity_roles), entity) do
    entity
  else
    ""
  end
end

fn check_shared_entity(registry :: DashboardRegistry, event_refs :: List<String>,
  entity :: String) -> Unit!String do
  let identities = for event in event_refs do
    event_entity(Map.get(registry.events, event), entity)
  end
  case identities do
    [] -> Ok(())
    first :: rest ->
      if first == "" || !List.all(rest, fn id -> id == first end) do
        Err("events #{String.join(event_refs, ", ")} must share entity #{entity}")
      else
        check_entity(registry, first)
      end
  end
end

pub fn check_query_references(registry :: DashboardRegistry, query :: JsonValue) -> Unit!String do
  let source = event_ids(dashboard_member(query, "source"))
  for id in source do
    check_event(registry, id)?
  end
  let kind = string(dashboard_member(query, "kind"))
  let requested_entity = string(dashboard_member(query, "entity"))
  let entity = if requested_entity == "" do "actor" else requested_entity end
  check_entity(registry, entity)?
  case kind do
    "funnel" ->
      let steps = for step in dashboard_array(dashboard_member(query, "steps")) do
        check_subject(registry, step, source)?
      end
      check_shared_entity(registry, List.flatten(steps), entity)?
    "retention" ->
      let cohort = check_subject(registry, dashboard_member(query, "cohort"), source)?
      let returning = check_subject(registry, dashboard_member(query, "return"), source)?
      check_shared_entity(registry, cohort ++ returning, entity)?
    "entities" -> check_shared_entity(registry, source, entity)?
    "entity_timeline" -> check_shared_entity(registry, source, entity)?
    _ -> ()
  end
  check_filters(registry, dashboard_member(query, "filters"), source)?
  for measure in dashboard_array(dashboard_member(query, "measures")) do
    let agg = string(dashboard_member(measure, "agg"))
    let numeric = List.contains(["sum", "avg", "min", "max", "p50", "p90", "p95", "p99"], agg)
    check_field(registry, string(dashboard_member(measure, "field")), Some(source), numeric)?
    check_filters(registry, dashboard_member(measure, "where"), source)?
  end
  let sort = dashboard_member(query, "sort")
  for id in strings(dashboard_member(query, "fields")) ++ strings(dashboard_member(query, "group_by"))
    ++ [string(dashboard_member(sort, "field"))] do
    check_field(registry, id, Some(source), false)?
  end
  let by = string(dashboard_member(sort, "by"))
  if !List.any(dashboard_array(dashboard_member(query, "measures")), fn measure -> string(dashboard_member(measure, "name")) == by end) do
    check_field(registry, by, Some(source), false)?
  end
  check_field(registry, string(dashboard_member(query, "field")), Some(source), kind == "distribution")
end

pub fn check_item_references(registry :: DashboardRegistry, item :: JsonValue,
  pages :: Set<String>) -> Unit!String do
  let config = dashboard_member(item, "config")
  let query = dashboard_member(item, "query")
  let source = Some(event_ids(dashboard_member(query, "source")))
  let measure_names = List.map(dashboard_array(dashboard_member(query, "measures")), fn measure -> string(dashboard_member(measure, "name")) end)
  let columns = List.map(dashboard_array(dashboard_member(config, "columns")), fn column -> string(dashboard_member(column, "key")) end)
  for id in columns ++ [string(dashboard_member(dashboard_member(config, "sort"), "column"))] do
    if !List.contains(measure_names, id) do
      check_field(registry, id, source, false)?
    end
  end
  for key in ["x", "y", "breakdown"] do
    check_field(registry, string(dashboard_member(config, key)), source, false)?
  end
  check_entity(registry, string(dashboard_member(config, "entity")))?
  for id in strings(dashboard_member(config, "event_types")) do
    check_event(registry, id)?
  end
  for item_link in [dashboard_member(item, "link"), dashboard_member(config, "row_link")] do
    check_entity(registry, string(dashboard_member(item_link, "entity")))?
    let page = string(dashboard_member(item_link, "page"))
    if page != "" && !Set.contains(pages, page) do
      return Err("linked page #{page} is missing from the dashboard")
    end
  end
  Ok(())
end

pub fn check_page_references(registry :: DashboardRegistry, page :: JsonValue) -> Unit!String do
  for control in dashboard_array(dashboard_member(dashboard_member(page, "filter_bar"), "controls")) do
    case string(dashboard_member(control, "primitive")) do
      "field_filter" -> check_field(registry, string(dashboard_member(control, "field")), None, false)?
      "group_switch" ->
        for id in strings(dashboard_member(control, "fields")) do
          check_field(registry, id, None, false)?
        end
        ()
      _ -> ()
    end
  end
  Ok(())
end
