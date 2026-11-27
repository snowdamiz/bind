from RecordJson import JsonValue

pub struct SavedReferences do
  events :: List<String>
  fields :: List<String>
  filters_severity :: Bool
end

fn member(value :: JsonValue, key :: String) -> JsonValue do
  case value do
    JsonObject(entries) ->
      case List.find(entries, fn ((name, _)) -> name == key end) do
        Some((_, child)) -> child
        None -> JsonNull
      end
    _ -> JsonNull
  end
end

fn elements(value :: JsonValue) -> List<JsonValue> do
  case value do
    JsonArray(values) -> values
    _ -> []
  end
end

fn text(value :: JsonValue) -> String do
  case value do
    JsonString(text) -> text
    _ -> ""
  end
end

fn strings(value :: JsonValue) -> List<String> do
  List.map(elements(value), text)
end

fn events(selector :: JsonValue) -> List<String> do
  case member(selector, "event") do
    JsonString(id) -> [id]
    _ -> strings(member(selector, "events"))
  end
end

fn measure_names(query :: JsonValue) -> List<String> do
  List.map(elements(member(query, "measures")), fn measure -> text(member(measure, "name")) end)
end

pub fn query_references(query :: JsonValue) -> SavedReferences do
  let selectors = elements(member(query, "steps")) ++ [member(query, "cohort"), member(query, "return")]
  let measures = elements(member(query, "measures"))
  let filters = elements(member(query, "filters"))
    ++ List.flat_map(measures ++ selectors, fn entry -> elements(member(entry, "where")) end)
  let filter_fields = List.map(filters, fn filter -> text(member(filter, "field")) end)
  let sort = member(query, "sort")
  let sort_by = text(member(sort, "by"))
  let sort_fields = if List.contains(measure_names(query), sort_by) do [] else [sort_by] end

  SavedReferences {
    events: events(member(query, "source")) ++ List.flat_map(selectors, events),
    fields: filter_fields ++ List.map(measures, fn measure -> text(member(measure, "field")) end)
      ++ strings(member(query, "fields")) ++ strings(member(query, "group_by"))
      ++ [text(member(query, "field")), text(member(sort, "field"))] ++ sort_fields,
    filters_severity: List.contains(filter_fields, "severity")
  }
end

fn item_queries(item :: JsonValue, config :: JsonValue) -> List<JsonValue> do
  case member(item, "query") do
    JsonNull ->
      case member(config, "bindings") do
        JsonObject(bindings) ->
          List.map(bindings, fn ((_, binding)) -> member(binding, "query") end)
        _ -> []
      end
    query -> [query]
  end
end

pub fn item_references(item :: JsonValue) -> SavedReferences do
  let config = member(item, "config")
  let queries = item_queries(item, config)
  let refs = List.map(queries, query_references)
  let names = List.flat_map(queries, measure_names)
  let columns = List.map(elements(member(config, "columns")), fn column -> text(member(column, "key")) end)
  let sort = text(member(member(config, "sort"), "column"))
  let field_columns = List.filter(columns ++ [sort], fn key -> !List.contains(names, key) end)
  let axes = List.map(["x", "y", "breakdown"], fn key -> text(member(config, key)) end)
  SavedReferences {
    events: strings(member(config, "event_types")) ++ List.flat_map(refs, fn ref -> ref.events end),
    fields: field_columns ++ axes ++ List.flat_map(refs, fn ref -> ref.fields end),
    filters_severity: false
  }
end
