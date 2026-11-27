from RankingQuery import read_query_value
from PatchEvidence import ItemFields
from PatchSnapshot import children, id_of, unique, value_text
from PatchTypes import ItemRef, PlannerControl, ScopeChoices, time_ranges
from PatchWire import patch_controls
from RecordJson import JsonValue

fn optional_string(key :: String, value :: Option<String>) -> List<(String, JsonValue)> do
  case value do
    Some(text) -> [(key, JsonString(text))]
    None -> []
  end
end

fn item_ref_id(ref :: ItemRef) -> String do
  case ref do CurrentItem(id) -> id end
end

fn control_spec(control :: PlannerControl) -> JsonValue do
  case control do
    TimeRangeControl(range, compare) ->
      let name = Option.and_then(range, fn selection ->
        Option.map(List.find(time_ranges(), fn((_, value)) -> value == selection end), fn((name, _)) -> name end)
      end)
      let compare_default = case compare do Some(flag) -> [("default_compare", JsonBool(flag))]; None -> [] end
      JsonObject([("primitive", JsonString("time_range"))] ++ optional_string("default", name) ++ compare_default)
    ScopeFilter(defaults) ->
      let scope = optional_string("env", defaults.env) ++ optional_string("service", defaults.services)
        ++ optional_string("release", defaults.release)
      JsonObject([("primitive", JsonString("scope_filter")), ("default", JsonObject(scope))])
    FieldFilter(field) ->
      JsonObject([("primitive", JsonString("field_filter")), ("field", JsonString(field))])
    SwitchGroup(switch) ->
      let allowed = List.map(switch.allowed, fn choice ->
        JsonObject([("value", JsonString(choice.value)), ("label", JsonString(choice.label))]) end)
      let targets = List.map(switch.target_items, fn target -> JsonString(item_ref_id(target)) end)
      let target_list = if List.length(targets) > 0 do [("target_items", JsonArray(targets))] else [] end
      JsonObject([("primitive", JsonString("group_switch")), ("allowed", JsonArray(allowed))]
        ++ optional_string("default", switch.default_field) ++ target_list)
  end
end

fn supports_group(item :: JsonValue) -> Bool do
  let query = read_query_value(item, "query")
  let kind = value_text(query, "kind")
  (kind == "series" || kind == "breakdown") && List.length(children(query, "group_by")) == 1
end

pub fn prepare_filter_bar(scope :: ScopeChoices, controls :: List<PlannerControl>,
  placed :: List<(JsonValue, ItemFields)>) -> JsonValue!String do
  let serialized = JsonArray(List.map(controls, control_spec))
  patch_controls(serialized, scope)?
  for control in controls do
    case control do
      FieldFilter(field) ->
        if !Regex.is_match(~r/\Afld_[0-9A-Za-z]{4,64}\z/, field)
          || !List.any(placed, fn((_, admitted)) -> List.contains(admitted.fields, field) end) do
          return Err("field filter lacks an admitted item on this page")
        end
      SwitchGroup(switch) ->
        let fields = List.map(switch.allowed, fn choice -> choice.value end)
        let ids = List.map(switch.target_items, item_ref_id)
        let targets = if List.length(ids) == 0 do
          List.filter(placed, fn((item, _)) -> supports_group(item) end)
        else
          List.filter(placed, fn((item, _)) -> List.contains(ids, id_of(item)) end)
        end
        if List.length(targets) == 0 || !unique(ids)
          || (List.length(ids) != 0 && List.length(ids) != List.length(targets))
          || !List.all(targets, fn((item, admitted)) ->
            supports_group(item) && List.all(fields, fn field ->
              Regex.is_match(~r/\Afld_[0-9A-Za-z]{4,64}\z/, field)
                && List.contains(admitted.fields, field) && List.contains(admitted.group_fields, field)
            end)
          end) do
          return Err("group switch lacks admitted fields or surviving targets on this page")
        end
      _ -> ()
    end
  end
  Ok(JsonObject([("controls", serialized)]))
end
