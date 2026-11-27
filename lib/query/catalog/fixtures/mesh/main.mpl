from Catalog.QueryCatalog import CatalogRequest, QueryCatalog, read_query_catalog, relation_fields
from Catalog.StorageHistory import EntityColumn, FieldSlot
from EventVisibility import EventDeletionJournal, EventDeletions, read_event_visibility
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import QueryWindow, RelationSource, compile_relation

fn refs(key :: String) -> List<String> do
  let raw = Env.get(key, "")
  if raw == "" do [] else String.split(raw, ",") end
end

fn column_name(column :: EntityColumn) -> String do
  case column do
    ActorColumn -> "actor"
    AccountColumn -> "account"
  end
end

fn slot_name(slot :: FieldSlot) -> String do
  case slot do
    NumberedSlot(index) -> "#{index}"
    OverflowSlot -> "extra"
    EntitySlot(column) -> column_name(column)
  end
end

fn print_catalog(catalog :: QueryCatalog) -> Unit do
  for event in catalog.event_ids do
    println("event|#{U64.to_string(event)}")
  end
  for template in catalog.templates do
    let event = Option.unwrap_or(template.event, "")
    println("template|#{template.id}|#{U64.to_string(template.storage_id)}|#{event}")
  end
  for field in catalog.fields do
    for era in field.eras do
      println("field|#{field.id}|#{U64.to_string(field.event_id)}|#{U64.to_string(era.template_id)}|#{era.parser_version}|#{slot_name(era.slot)}")
    end
  end
  for entity in catalog.entities do
    println("entity|#{entity.id}|#{column_name(entity.column)}")
  end
  ()
end

fn read_relation(pool :: PoolHandle, org :: String, catalog :: QueryCatalog) -> Unit!String do
  let fields = relation_fields(catalog)?
  let project = catalog.project_id
  let snapshot = read_event_visibility(pool, org, project)?
  let start = Env.get_int("CATALOG_MINUTE", 0) * 1000000
  let window = QueryWindow { from_ns: start, until_ns: start + 60000000000 }
  let journal = EventDeletionJournal { project_id: project, deletions: EventDeletions.ExcludeRecords([]) }
  let source = RelationSource.EventRows(snapshot, catalog.event_ids)
  let relation = compile_relation(project, window, source, journal, fields)?
  let reader = ClickHouseLogReader {
    endpoint: Env.get("CATALOG_CH", ""),
    user: "fixture_dash",
    password: ""
  }
  let request = List.reduce(relation.parameters, scoped_log_request(reader, project, 12000, 4096),
    fn result, parameter -> Http.query(result, parameter.name, parameter.value) end)
  let columns = for index in 0..List.length(fields) do
    ", ifNull(toString(f#{index}), 'null')"
  end
  let sql = "SELECT env#{String.join(columns, "")} FROM (#{relation.sql}) ORDER BY env FORMAT TabSeparatedRaw"
  let response = Http.send(Http.body(request, sql))?
  if response.status != 200 do
    return Err(response.body)
  end
  println(String.trim(response.body))
  Ok(())
end

fn exercise(pool :: PoolHandle) -> Unit!String do
  let project = Env.get_int("CATALOG_PROJECT", 1)
  let org = Env.get("CATALOG_ORG", "00000000-0000-0000-0000-000000000001")
  let catalog = read_query_catalog(pool, org, project, CatalogRequest {
    events: refs("CATALOG_EVENTS"),
    templates: refs("CATALOG_TEMPLATES"),
    fields: refs("CATALOG_FIELDS"),
    entities: refs("CATALOG_ENTITIES")
  })?
  if Env.get("CATALOG_CH", "") != "" do
    read_relation(pool, org, catalog)?
  else
    print_catalog(catalog)
  end
  Ok(())
end

fn run() -> Unit!String do
  let pool = Pool.open(Env.get("CATALOG_PG", ""), 1, 1, 5000)?
  let result = exercise(pool)
  Pool.close(pool)
  result
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(reason) ->
      println(reason)
      Process.exit(1)
  end
end
