from CandidatePayload import compare_ids
from PatchTypes import (
  CandidateOption, PlannerContext, binding_name_pattern, description_limit, group_fields,
  max_bindings, max_controls, max_group_fields, max_operations, note_limit, option_wire,
  page_icons, retirement_reasons, size_presets, time_ranges, title_limit
)
from PlannerContext import current_items, current_sections

fn object_members(properties :: List<(String, String)>) -> String do
  "{" <> String.join(List.map(properties, fn((key, schema)) -> Json.encode_string(key) <> ":" <> schema end), ",") <> "}"
end

fn object_schema(required :: List<(String, String)>, optional :: List<(String, String)>) -> String do
  let names = Json.encode(List.map(required, fn((key, _)) -> key end))
  let properties = object_members(required ++ optional)
  """{"type":"object","additionalProperties":false,"required":#{names},"properties":#{properties}}"""
end

fn never() -> String = """{"not":{}}"""

fn enum_schema(values :: List<String>) -> String do
  if List.length(values) == 0 do return never() end
  let encoded = Json.encode(List.sort(Set.to_list(Set.from_list(values)), compare_ids))
  """{"type":"string","enum":#{encoded}}"""
end

fn encoded_enum(encoded :: String) -> String = """{"enum":[#{encoded}]}"""

fn ref(name :: String) -> String = object_members([("$ref", Json.encode_string("#/$defs/" <> name))])

fn array_schema(item :: String, min :: Int, max :: Int) -> String do
  """{"type":"array","minItems":#{min},"maxItems":#{max},"items":#{item}}"""
end

fn alternatives(values :: List<String>) -> String do
  case values do
    [] -> never()
    [value] -> value
    _ ->
      let encoded = String.join(values, ",")
      """{"anyOf":[#{encoded}]}"""
  end
end

fn text_schema(min :: Int, max :: Int) -> String do
  """{"type":"string","minLength":#{min},"maxLength":#{max}}"""
end

fn variant(tag :: String, name :: String, required :: List<(String, String)>, optional :: List<(String, String)>) -> String do
  object_schema([(tag, encoded_enum(Json.encode_string(name)))] ++ required, optional)
end

fn all_options(ctx :: PlannerContext) -> List<CandidateOption> do
  List.flat_map(ctx.candidates, fn row -> row.evidence.options end)
    ++ List.flat_map(current_items(ctx.pages), fn item -> item.evidence.options end)
end

fn options(ctx :: PlannerContext) -> String do
  let pairs = for option in all_options(ctx) do option_wire(option) end
  let names = List.sort(Set.to_list(Set.from_list(List.map(pairs, fn((name, _)) -> name end))), compare_ids)
  let variants = for name in names do
    let values = for (key, value) in pairs when key == name do value end
    let encoded = String.join(List.sort(Set.to_list(Set.from_list(values)), compare_ids), ",")
    variant("op", "set_option", [("item", ref("item")), ("option", encoded_enum(Json.encode_string(name))), ("value", encoded_enum(encoded))], [])
  end
  alternatives(variants)
end

fn controls(ctx :: PlannerContext) -> String do
  let scopes = object_schema([], [("env", enum_schema(ctx.scope.env)), ("service", enum_schema(ctx.scope.services)),
    ("release", enum_schema(ctx.scope.release))])
  let group = enum_schema(group_fields(all_options(ctx)))
  let allowed = array_schema(object_schema([("value", group), ("label", ref("title"))], []), 1, max_group_fields())
  alternatives([
    variant("primitive", "time_range", [], [("default", ref("range")), ("default_compare", """{"type":"boolean"}""")]),
    variant("primitive", "scope_filter", [], [("default", scopes)]),
    variant("primitive", "field_filter", [("field", ref("field"))], []),
    variant("primitive", "group_switch", [("allowed", allowed)],
      [("default", group), ("target_items", array_schema(ref("item"), 1, 60))])
  ])
end

fn operations(ctx :: PlannerContext) -> String do
  let after_page = [("after", ref("page"))]
  let after_section = [("after", ref("section"))]
  let after_item = [("after", ref("item"))]
  let description = [("description", text_schema(0, description_limit()))]
  let title = ("title", ref("title"))
  let item = ("item", ref("item"))
  let section = ("section", ref("section"))
  let page = ("page", ref("page"))
  let candidate = ("candidate", ref("candidate"))
  alternatives([
    variant("op", "add_page", [("ref", ref("new_page")), title, ("icon", enum_schema(List.map(page_icons(), fn((key, _)) -> key end)))], after_page),
    variant("op", "add_section", [page, ("ref", ref("new_section")), title], after_section),
    variant("op", "add_item", [section, candidate, title, ("size", enum_schema(List.map(size_presets(), fn((key, _)) -> key end)))], description),
    variant("op", "set_text", [("target", alternatives([ref("page"), ref("section")])), title], []),
    variant("op", "set_text", [("target", ref("item")), title], description),
    options(ctx),
    variant("op", "replace_item", [item, candidate, title], description),
    variant("op", "move_item", [item, section], after_item),
    variant("op", "retire_item", [item, ("reason_code", enum_schema(List.map(retirement_reasons(), fn((key, _)) -> key end)))], []),
    variant("op", "add_note", [section, ("text", text_schema(1, note_limit()))], [("bindings", ref("bindings"))]),
    variant("op", "set_filter_bar", [page, ("controls", array_schema(controls(ctx), 0, max_controls()))], [])
  ])
end

## A JSON Schema body for CompletionInput.schema. Ordering and page membership are checked by the decoder.
pub fn planner_response_schema(ctx :: PlannerContext) -> Json!String do
  let pages = List.map(ctx.pages, fn page -> page.id end)
  let sections = List.map(current_sections(ctx.pages), fn section -> section.id end)
  let items = current_items(ctx.pages)
  let fields = List.flat_map(items, fn item -> item.evidence.fields end)
    ++ List.flat_map(ctx.candidates, fn row -> row.evidence.fields end)
  let scalar_ids = for row in ctx.candidates when Option.is_some(row.scalar_measure) do row.id end
  let bindings = object_members([("type", "\"object\""), ("additionalProperties", "false"),
    ("maxProperties", "#{max_bindings()}"),
    ("patternProperties", object_members([(binding_name_pattern(), enum_schema(scalar_ids))]))])
  let defs = object_members([
    ("existing_page", enum_schema(pages)), ("existing_section", enum_schema(sections)),
    ("new_page", enum_schema(ctx.new_pages)), ("new_section", enum_schema(ctx.new_sections)),
    ("page", alternatives([ref("existing_page"), ref("new_page")])),
    ("section", alternatives([ref("existing_section"), ref("new_section")])),
    ("item", enum_schema(List.map(items, fn item -> item.id end))),
    ("candidate", enum_schema(List.map(ctx.candidates, fn row -> row.id end))),
    ("field", enum_schema(fields)), ("title", text_schema(1, title_limit())),
    ("range", enum_schema(List.map(time_ranges(), fn((key, _)) -> key end))), ("bindings", bindings)
  ])
  let base = case ctx.base_revision do
    None -> "null"
    Some(value) -> Json.encode_string(value)
  end
  let properties = object_members([("run", encoded_enum(Json.encode_string(ctx.run))),
    ("base_revision", encoded_enum(base)), ("ops", array_schema(operations(ctx), 0, max_operations()))])
  Json.parse("""
    {"type":"object","additionalProperties":false,"required":["run","base_revision","ops"],
     "$defs":#{defs},"properties":#{properties}}
    """)
end
