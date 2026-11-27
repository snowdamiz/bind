from PatchTypes import (
  GroupOption, GroupSwitch, ItemEvidence, ItemRef, PatchText, PlannerCandidate, PlannerContext, PlannerControl,
  ScalarBinding, ScopeChoices, ScopeDefaults, description_limit, max_bindings, max_controls,
  max_group_fields, note_limit, time_ranges, title_limit
)
from RecordJson import JsonValue
from RankingQuery import member

pub fn patch_object(value :: JsonValue) -> List<(String, JsonValue)>!String do
  case value do
    JsonObject(fields) ->
      let keys = List.map(fields, fn((key, _)) -> key end)
      if Set.size(Set.from_list(keys)) != List.length(keys) do
        Err("duplicate object key")
      else
        Ok(fields)
      end
    _ -> Err("expected an object")
  end
end

pub fn close_patch_object(fields :: List<(String, JsonValue)>, required :: List<String>, optional :: List<String>) -> Unit!String do
  let keys = List.map(fields, fn((key, _)) -> key end)
  if !List.all(keys, fn key -> List.contains(required, key) || List.contains(optional, key) end) do
    return Err("unknown object key")
  end
  if !List.all(required, fn key -> List.contains(keys, key) end) do
    return Err("missing required key")
  end
  Ok(())
end

pub fn patch_optional_member(fields :: List<(String, JsonValue)>, key :: String) -> Option<JsonValue> do
  case List.find(fields, fn((name, _)) -> name == key end) do
    Some((_, value)) -> Some(value)
    None -> None
  end
end

pub fn patch_string(value :: JsonValue) -> String!String do
  case value do
    JsonString(value) -> Ok(value)
    _ -> Err("expected a string")
  end
end

fn patch_boolean(value :: JsonValue) -> Bool!String do
  case value do
    JsonBool(value) -> Ok(value)
    _ -> Err("expected a boolean")
  end
end

pub fn patch_array(value :: JsonValue, min :: Int, max :: Int) -> List<JsonValue>!String do
  case value do
    JsonArray(values) when List.length(values) >= min && List.length(values) <= max -> Ok(values)
    _ -> Err("array is missing or outside its bounds")
  end
end

pub fn patch_choice<T>(value :: JsonValue, allowed :: List<(String, T)>) -> T!String do
  let key = patch_string(value)?
  case List.find(allowed, fn((name, _)) -> name == key end) do
    Some((_, selected)) -> Ok(selected)
    None -> Err("value is not an allowed choice")
  end
end

fn listed(value :: JsonValue, allowed :: List<String>) -> String!String do
  let id = patch_string(value)?
  if List.contains(allowed, id) do Ok(id) else Err("value is not authorized") end
end

pub fn patch_candidate(ctx :: PlannerContext, value :: JsonValue) -> PlannerCandidate!String do
  let id = patch_string(value)?
  Option.ok_or(List.find(ctx.candidates, fn row -> row.id == id end), "unknown candidate reference")
end

fn plain_text(value :: JsonValue, min :: Int, max :: Int) -> String!String do
  let text = patch_string(value)?
  if String.length(text) < min || String.length(text) > max
    || (min > 0 && String.trim(text) == "")
    || Regex.is_match(~r/[\p{Cc}&&[^\n]]|<[A-Za-z!?\/]/, text) do
    return Err("text must be plain and within its bounds")
  end
  Ok(text)
end

pub fn patch_heading(value :: JsonValue) -> String!String do
  let title = plain_text(value, 1, title_limit())?
  if Regex.is_match(~r/[\p{N}\n]/, title) do
    return Err("heading must be one line without literal numbers")
  end
  Ok(title)
end

fn authored_tokens(text :: String, allowed :: List<String>) -> Bool do
  let words = Regex.split(~r/[^\p{L}\p{N}_.+,%-]+/, text)
  List.all(words, fn(word) do
    let token = Regex.replace(~r/[.,]+\z|\A[.,]+/, word, "")
    !Regex.is_match(~r/\p{N}/, token) || List.contains(allowed, token)
  end)
end

pub fn patch_item_text(fields :: List<(String, JsonValue)>, evidence :: ItemEvidence) -> PatchText!String do
  let title = plain_text(member(fields, "title"), 1, title_limit())?
  if String.contains(title, "\n") do return Err("title must be one line") end
  let description = case patch_optional_member(fields, "description") do
    Some(value) -> Some(plain_text(value, 0, description_limit())?)
    None -> None
  end
  let safe_title = if authored_tokens(title, evidence.text_tokens) do title else evidence.fallback.title end
  let safe_description = case description do
    Some(text) when !authored_tokens(text, evidence.text_tokens) -> evidence.fallback.description
    _ -> description
  end
  Ok(PatchText { title: safe_title, description: safe_description })
end

fn note_bindings(ctx :: PlannerContext, value :: JsonValue) -> List<ScalarBinding>!String do
  let bindings = patch_object(value)?
  if List.length(bindings) > max_bindings() do return Err("too many note bindings") end
  let resolved = for (name, reference) in bindings do
    if !Regex.is_match(~r/\A[a-z][a-z0-9_]{0,63}\z/, name) do
      return Err("invalid note binding name")
    end
    let row = patch_candidate(ctx, reference)?
    let measure = Option.ok_or(row.scalar_measure, "note binding must name a single-measure scalar candidate")?
    ScalarBinding { name: name, candidate: row, measure: measure }
  end
  Ok(resolved)
end

fn note_placeholders(text :: String) -> List<String>!String do
  let marked = Regex.replace(~r/(\[[^\]\n]+\]\([^)\n]+\)|\{\{[a-z][a-z0-9_]{0,63}\}\})/, text, "\0\${1}\0")
  let parts = for part in String.split(marked, "\0") do
    case Regex.captures(~r/\A\{\{([a-z][a-z0-9_]{0,63})\}\}\z/, part) do
      Some(captures) -> [List.get(captures, 1)]
      None ->
        let visible = case Regex.captures(~r/\A\[([^\]\n]+)\]\(([^)\n]+)\)\z/, part) do
          Some(captures) ->
            let href = List.get(captures, 2)
            if !Regex.is_match(~r/\A(?:https?:\/\/[A-Za-z0-9.-]+(?::[0-9]{1,5})?(?:[\/?#][^\\\s\p{Cc}<>]*)?|\/(?:[^\/\\\s\p{Cc}<>][^\\\s\p{Cc}<>]*)?)\z/i, href) do
              return Err("invalid note link")
            end
            List.get(captures, 1)
          None -> part
        end
        if Regex.is_match(~r/\p{N}|\{\{|\}\}/, visible) do
          return Err("note values must use named bindings")
        end
        []
    end
  end
  Ok(List.flatten(parts))
end

pub fn patch_note(ctx :: PlannerContext, fields :: List<(String, JsonValue)>) -> (String, List<ScalarBinding>)!String do
  let text = plain_text(member(fields, "text"), 1, note_limit())?
  let resolved = case patch_optional_member(fields, "bindings") do
    Some(value) -> note_bindings(ctx, value)?
    None -> []
  end
  let placeholders = note_placeholders(text)?
  let names = Set.from_list(placeholders)
  if Set.size(names) != List.length(resolved) || !List.all(resolved, fn binding -> Set.contains(names, binding.name) end) do
    return Err("note placeholders and bindings must match")
  end
  Ok((text, resolved))
end

fn optional_listed(fields :: List<(String, JsonValue)>, key :: String, allowed :: List<String>) -> Option<String>!String do
  case patch_optional_member(fields, key) do
    Some(value) -> Ok(Some(listed(value, allowed)?))
    None -> Ok(None)
  end
end

fn scope_defaults(value :: JsonValue, scope :: ScopeChoices) -> ScopeDefaults!String do
  let fields = patch_object(value)?
  close_patch_object(fields, [], ["env", "service", "release"])?
  let env = optional_listed(fields, "env", scope.env)?
  let services = optional_listed(fields, "service", scope.services)?
  let release = optional_listed(fields, "release", scope.release)?
  Ok(ScopeDefaults { env: env, services: services, release: release })
end

fn group_switch(fields :: List<(String, JsonValue)>) -> GroupSwitch!String do
  close_patch_object(fields, ["primitive", "allowed"], ["default", "target_items"])?
  let entries = patch_array(member(fields, "allowed"), 1, max_group_fields())?
  let choices = for entry in entries do
    let fields = patch_object(entry)?
    close_patch_object(fields, ["value", "label"], [])?
    let value = patch_string(member(fields, "value"))?
    let label = patch_heading(member(fields, "label"))?
    GroupOption { value: value, label: label }
  end
  let values = List.map(choices, fn choice -> choice.value end)
  if Set.size(Set.from_list(values)) != List.length(values) do return Err("duplicate group choice") end
  let default_field = optional_listed(fields, "default", values)?
  let targets = case patch_optional_member(fields, "target_items") do
    Some(value) -> patch_array(value, 1, 60)?
    None -> []
  end
  let refs = for target in targets do patch_string(target)? end
  if Set.size(Set.from_list(refs)) != List.length(refs) do return Err("duplicate group target") end
  Ok(GroupSwitch { allowed: choices, default_field: default_field, target_items: List.map(refs, fn id -> CurrentItem(id) end) })
end

fn control(value :: JsonValue, scope :: ScopeChoices) -> PlannerControl!String do
  let fields = patch_object(value)?
  case patch_string(member(fields, "primitive"))? do
    "time_range" ->
      close_patch_object(fields, ["primitive"], ["default", "default_compare"])?
      let range = case patch_optional_member(fields, "default") do
        Some(value) -> Some(patch_choice(value, time_ranges())?)
        None -> None
      end
      let compare = case patch_optional_member(fields, "default_compare") do
        Some(value) -> Some(patch_boolean(value)?)
        None -> None
      end
      Ok(TimeRangeControl(range, compare))
    "scope_filter" ->
      close_patch_object(fields, ["primitive"], ["default"])?
      let defaults = case patch_optional_member(fields, "default") do
        Some(value) -> scope_defaults(value, scope)?
        None -> ScopeDefaults { env: None, services: None, release: None }
      end
      Ok(ScopeFilter(defaults))
    "field_filter" ->
      close_patch_object(fields, ["primitive", "field"], [])?
      let field = patch_string(member(fields, "field"))?
      Ok(FieldFilter(field))
    "group_switch" ->
      let switch = group_switch(fields)?
      Ok(SwitchGroup(switch))
    _ -> Err("unknown control primitive")
  end
end

fn control_key(control :: PlannerControl) -> String do
  case control do
    TimeRangeControl(_, _) -> "time_range"
    ScopeFilter(_) -> "scope_filter"
    FieldFilter(id) -> "field_filter:" <> id
    SwitchGroup(_) -> "group_switch"
  end
end

pub fn patch_controls(value :: JsonValue, scope :: ScopeChoices) -> List<PlannerControl>!String do
  let entries = patch_array(value, 0, max_controls())?
  let decoded = for entry in entries do control(entry, scope)? end
  let keys = List.map(decoded, control_key)
  if Set.size(Set.from_list(keys)) != List.length(keys) do return Err("duplicate page control") end
  Ok(decoded)
end
