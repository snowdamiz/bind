from PatchTypes import CurrentItemSpec, CurrentPageSpec, CurrentSectionSpec, PlannerContext
from PlannerContext import current_items, current_sections
from RecordJson import JsonValue

pub struct PlannerReferences do
  wire :: PlannerContext
  actual :: Map<String, String>
end

## The model sees local layout references. The exact revision supplies their
## stable mapping on resume. Persistent identifiers stay on the worker.
pub fn planner_references(ctx :: PlannerContext) -> PlannerReferences do
  let pages = for (index, page) in List.enumerate(ctx.pages) do
    (page.id, "page#{index + 1}")
  end
  let sections = for (index, section) in List.enumerate(current_sections(ctx.pages)) do
    (section.id, "section#{index + 1}")
  end
  let items = for (index, item) in List.enumerate(current_items(ctx.pages)) do
    (item.id, "item#{index + 1}")
  end
  let ids = pages ++ sections ++ items
  let aliases = Map.from_list(ids)
  let layout = for page in ctx.pages do
    let sections = for section in page.sections do
      let items = for item in section.items do
        %{item | id: Map.get(aliases, item.id)}
      end
      %{section | id: Map.get(aliases, section.id), items: items}
    end
    %{page | id: Map.get(aliases, page.id), sections: sections}
  end
  let actual = Map.from_list(List.map(ids, fn((id, reference)) -> (reference, id) end))
  PlannerReferences { wire: %{ctx | pages: layout}, actual: actual }
end

fn resolve_reference(value :: JsonValue, actual :: Map<String, String>) -> JsonValue do
  case value do
    JsonString(id) when Map.has_key(actual, id) -> JsonString(Map.get(actual, id))
    _ -> value
  end
end

pub fn restore_planner_references(value :: JsonValue, actual :: Map<String, String>) -> JsonValue do
  case value do
    JsonObject(fields) ->
      let restored = for (key, child) in fields do
        let resolved = case (key, child) do
          ("target_items", JsonArray(items)) -> JsonArray(List.map(items, fn item -> resolve_reference(item, actual) end))
          _ when List.contains(["page", "section", "item", "target", "after"], key) -> resolve_reference(child, actual)
          _ -> restore_planner_references(child, actual)
        end
        let entry = (key, resolved)
        entry
      end
      JsonObject(restored)
    JsonArray(entries) -> JsonArray(List.map(entries, fn child -> restore_planner_references(child, actual) end))
    _ -> value
  end
end
