# Adapter for the historical catalog format. The trie and captures are from
# lib/matcher, not the historical benchmark's local Matcher module.
import Matcher
from Matcher import Step, Trie, Capture
from HoleClasses import HoleClass

pub struct Catalog do
  trie :: Trie
  fields :: Map<Int, List<HoleClass>>
end

pub fn valid_catalog_id(id :: Int, expected :: Int) -> Bool do
  expected > 0 && id == expected
end

pub fn same_capture_count(declared :: Int, actual :: Int) -> Bool do
  declared >= 0 && declared == actual
end

pub fn step_from_text(text :: String) -> Step do
  case text do
    "@int" -> Step.Wildcard(HoleClass.Integer)
    "@float" -> Step.Wildcard(HoleClass.Decimal)
    "@word" -> Step.Wildcard(HoleClass.Word)
    "@until" -> Step.Wildcard(HoleClass.Until)
    # Every historical literal is a whole token. Keep the separator on both
    # sides so normalization cannot accidentally allow a joined wildcard.
    _ -> Step.Literal(" " <> text <> " ")
  end
end

fn field_classes(steps :: List<Step>) -> List<HoleClass> do
  case steps do
    [] -> []
    Step.Wildcard(class) :: rest -> [class] ++ field_classes(rest)
    Step.Literal(_) :: rest -> field_classes(rest)
  end
end

fn add_catalog(lines :: List<String>, index :: Int, catalog :: Catalog) -> Catalog!String do
  if index == List.length(lines) do
    return Ok(catalog)
  end
  let parts = String.split(List.get(lines, index), "\t")
  if List.length(parts) != 2 do
    return Err("bad template row #{index}")
  end
  let id = Option.ok_or(String.to_int(List.get(parts, 0)), "bad template ID at row #{index}")?
  if !valid_catalog_id(id, index + 1) do
    return Err("bad template ID at row #{index}")
  end
  let steps = List.map(String.split(List.get(parts, 1), " "), step_from_text)
  let trie = Matcher.add_template(catalog.trie, id, steps)?
  let fields = Map.put(catalog.fields, id, field_classes(steps))
  add_catalog(lines, index + 1, Catalog { trie: trie, fields: fields })
end

pub fn compile_catalog(lines :: List<String>) -> Catalog!String do
  add_catalog(lines, 0, Catalog { trie: Matcher.empty_trie(), fields: Map.new() })
end

# Capture text is returned by the production matcher. Convert using the
# selected template's declared types, never the expected manifest or body
# generator. The historical row format includes type tags and normalizes
# signed integers and finite floats. Any failed conversion is a gate error.
pub fn render_field(class :: HoleClass, text :: String) -> String!String do
  case class do
    HoleClass.Integer ->
      let value = Option.ok_or(String.to_int(text), "invalid integer capture")?
      Ok("i:#{value}")
    HoleClass.Decimal ->
      let value = Option.ok_or(String.to_float(text), "invalid float capture")?
      if value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308 do
        Ok("f:#{value}")
      else
        Err("nonfinite float capture")
      end
    HoleClass.Word -> Ok("s:#{text}")
    HoleClass.Until -> Ok("s:#{text}")
    _ -> Err("unsupported benchmark capture class")
  end
end

fn render_fields(classes :: List<HoleClass>,
  captures :: List<Capture>,
  row :: String) -> String!String do
  case (classes, captures) do
    ([], []) -> Ok(row)
    (class :: remaining, capture :: rest) ->
      let label = render_field(class, capture.text)?
      render_fields(remaining, rest, row <> "\t" <> label)
    _ -> Err("capture count differs from the selected template")
  end
end

pub fn render_row(catalog :: Catalog, body :: String) -> String!String do
  case Matcher.match_body(catalog.trie, body)? do
    None -> Ok("-")
    Some(hit) ->
      if !Map.has_key(catalog.fields, hit.template_id) do
        return Err("matcher returned unknown template #{hit.template_id}")
      end
      let classes = Map.get(catalog.fields, hit.template_id)
      if !same_capture_count(List.length(classes), List.length(hit.captures)) do
        return Err("capture count differs from the selected template")
      end
      render_fields(classes, hit.captures, "#{hit.template_id}")
  end
end
