# A publication supplies the fields still live for one event type, including
# fields of older parser versions that are still in use. This module owns
# physical storage assignments, not parser-version or retention policy.
pub struct Field do
  id :: String
  name :: String
  field_type :: String
  unit :: Option<String>
  entity_role :: String
end

pub struct Assignment do
  field :: Field
  slot :: String
  live :: Bool
end

pub struct SlotPlan do
  history :: List<Assignment>
  extra_field_ids :: List<String>
end

struct HistoryIndex do
  by_id :: Map<String, Assignment>
  live_names :: Set<String>
  occupied :: Set<String>
end

fn nonblank(text :: String) -> Bool do
  text != "" && String.trim(text) == text && !String.contains(text, "\0")
end

fn valid_id(id :: String) -> Bool do
  let raw = Bytes.from_utf8(id)
  # Public FieldId: the four-byte prefix followed by 4..64 ASCII alphanumerics.
  let size = Bytes.length(raw)
  if !String.starts_with(id, "fld_") || size < 8 || size > 68 do
    return false
  end
  for byte in List.drop(Bytes.to_list(raw), 4) do
    if !((byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)) do
      return false
    end
  end
  true
end

fn validate_field(field :: Field) -> Unit!String do
  if !valid_id(field.id) do
    return Err("invalid field ID: " <> field.id)
  end
  if !nonblank(field.name) do
    return Err("invalid field name for " <> field.id)
  end
  if !List.contains(["string", "int", "float", "bool", "timestamp", "enum", "json"], field.field_type) do
    return Err("invalid field type for " <> field.id)
  end
  if !List.contains(["none", "user", "account"], field.entity_role) do
    return Err("invalid entity role for " <> field.id)
  end
  case field.unit do
    Some(unit) when !nonblank(unit) -> Err("invalid field unit for " <> field.id)
    _ -> Ok(())
  end
end

# Exact physical columns in section 6. Both string and enum fields use the
# String family. There is no typed JSON column; JSON uses extra.
fn typed_columns(field_type :: String) -> List<String> do
  case field_type do
    "string" -> string_columns()
    "enum" -> string_columns()
    "int" -> ["i01", "i02", "i03", "i04", "i05", "i06", "i07", "i08", "i09", "i10", "i11", "i12"]
    "float" -> ["f01", "f02", "f03", "f04", "f05", "f06", "f07", "f08", "f09", "f10", "f11", "f12"]
    "bool" -> ["b01", "b02", "b03", "b04"]
    "timestamp" -> ["t01", "t02", "t03", "t04"]
    _ -> []
  end
end

fn string_columns() -> List<String> do
  ["s01", "s02", "s03", "s04", "s05", "s06", "s07", "s08", "s09", "s10", "s11", "s12",
   "s13", "s14", "s15", "s16", "s17", "s18", "s19", "s20", "s21", "s22", "s23", "s24"]
end

fn dedicated_column(entity_role :: String) -> Option<String> do
  case entity_role do
    "user" -> Some("actor")
    "account" -> Some("account")
    _ -> None
  end
end

fn dedicated_eligible(field_type :: String) -> Bool do
  field_type == "string"
end

fn candidate_columns(field :: Field) -> List<String> do
  let typed = typed_columns(field.field_type)
  # Only declared string fields can own actor/account; enums share s01..s24.
  if dedicated_eligible(field.field_type) do
    case dedicated_column(field.entity_role) do
      Some(slot) -> [slot] ++ typed
      _ -> typed
    end
  else
    typed
  end
end

fn compatible_role(slot :: String, entity_role :: String) -> Bool do
  case slot do
    "actor" -> entity_role == "user"
    "account" -> entity_role == "account"
    _ -> true
  end
end

# A new primary must be normalized by the parser before publication. Once
# the dedicated slot is reserved (even by a retired field), secondary fields
# may use their declared typed pools or extra.
fn needs_primary_normalization(field_type :: String, entity_role :: String, occupied :: Set<String>) -> Bool do
  case dedicated_column(entity_role) do
    Some(slot) -> !Set.contains(occupied, slot) && !dedicated_eligible(field_type)
    None -> false
  end
end

fn first_free(candidates :: List<String>, occupied :: Set<String>) -> String do
  case candidates do
    [] -> "extra"
    slot :: rest ->
      if Set.contains(occupied, slot) do
        first_free(rest, occupied)
      else
        slot
      end
  end
end

fn reserve(occupied :: Set<String>, slot :: String) -> Set<String> do
  if slot == "extra" do
    occupied
  else
    Set.add(occupied, slot)
  end
end

fn index_history(history :: List<Assignment>, index :: HistoryIndex) -> HistoryIndex!String do
  case history do
    [] -> Ok(index)
    previous :: rest ->
      let field = previous.field
      validate_field(field)?
      if Map.has_key(index.by_id, field.id) do
        return Err("duplicate historical field ID: " <> field.id)
      end
      if previous.live && Set.contains(index.live_names, field.name) do
        return Err("duplicate live historical field name: " <> field.name)
      end
      if previous.slot != "extra" && !List.contains(candidate_columns(field), previous.slot) do
        return Err("invalid historical slot for " <> field.id <> ": " <> previous.slot)
      end
      if previous.slot != "extra" && Set.contains(index.occupied, previous.slot) do
        return Err("reused historical slot: " <> previous.slot)
      end
      let names = if previous.live do
        Set.add(index.live_names, field.name)
      else
        index.live_names
      end
      index_history(rest, HistoryIndex {
        by_id: Map.put(index.by_id, field.id, previous),
        live_names: names,
        occupied: reserve(index.occupied, previous.slot)
      })
  end
end

fn same_unit(first :: Option<String>, second :: Option<String>) -> Bool do
  case (first, second) do
    (None, None) -> true
    (Some(a), Some(b)) -> a == b
    _ -> false
  end
end

fn index_desired(desired :: List<Field>, by_id :: Map<String, Field>, names :: Set<String>, historical :: Map<String, Assignment>) -> Map<String, Field>!String do
  case desired do
    [] -> Ok(by_id)
    field :: rest ->
      validate_field(field)?
      if Map.has_key(by_id, field.id) do
        return Err("duplicate requested field ID: " <> field.id)
      end
      if Set.contains(names, field.name) do
        return Err("duplicate requested field name: " <> field.name)
      end
      if Map.has_key(historical, field.id) do
        let previous = Map.get(historical, field.id)
        if previous.field.field_type != field.field_type || !same_unit(previous.field.unit, field.unit) do
          return Err("type or unit change requires a new field ID: " <> field.id)
        end
        if !compatible_role(previous.slot, field.entity_role) do
          return Err("entity role incompatible with historical slot " <> previous.slot <> ": " <> field.id)
        end
      end
      index_desired(rest, Map.put(by_id, field.id, field), Set.add(names, field.name), historical)
  end
end

fn refresh_history(history :: List<Assignment>, desired :: Map<String, Field>) -> List<Assignment> do
  for previous in history do
    let field = previous.field
    if Map.has_key(desired, field.id) do
      let current = Map.get(desired, field.id)
      # A name can change. The original type, unit, allocation role and slot
      # are immutable. Dedicated-slot role changes have already been rejected.
      let renamed = %{field | name: current.name}
      %{previous | field: renamed, live: true}
    else
      %{previous | live: false}
    end
  end
end

fn allocate_new(desired :: List<Field>, historical :: Map<String, Assignment>, occupied :: Set<String>, added :: List<Assignment>) -> List<Assignment>!String do
  case desired do
    [] -> Ok(List.reverse(added))
    field :: rest ->
      if Map.has_key(historical, field.id) do
        # An ordinary historical column cannot become the first dedicated
        # entity column without rewriting its immutable storage assignment.
        # A primary already reserved earlier in this publication or history
        # makes an ordinary field eligible as a secondary instead.
        case dedicated_column(field.entity_role) do
          Some(slot) ->
            if !Set.contains(occupied, slot) do
              return Err("historical field cannot become primary " <> field.entity_role <> ": " <> field.id)
            end
          None -> ()
        end
        allocate_new(rest, historical, occupied, added)
      else
        if needs_primary_normalization(field.field_type, field.entity_role, occupied) do
          return Err("primary " <> field.entity_role <> " field requires string: " <> field.id)
        end
        let slot = first_free(candidate_columns(field), occupied)
        let assignment = Assignment { field: field, slot: slot, live: true }
        allocate_new(rest, historical, reserve(occupied, slot), [assignment] ++ added)
      end
  end
end

# All extra keys are field IDs, not mutable names. Distinct fields share the
# extra column, but never the same key. Retired extra fields retain their keys.
pub fn extra_key(assignment :: Assignment) -> Option<String> do
  if assignment.slot == "extra" do
    Some(assignment.field.id)
  else
    None
  end
end

# Atomically plan one schema publication. No history entry disappears, so a
# removed field's column stays reserved even after all old rows expire. This
# is deliberately stricter than retention: reclamation requires external
# retention/version evidence that this pure function cannot establish.
# New fields are allocated in the supplied (publication/declaration) order;
# history order never decides which physical columns are free.
pub fn assign_slots(history :: List<Assignment>, desired :: List<Field>) -> SlotPlan!String do
  let index = index_history(history, HistoryIndex {
    by_id: Map.new(), live_names: Set.new(), occupied: Set.new()
  })?
  let desired_index = index_desired(desired, Map.new(), Set.new(), index.by_id)?
  let existing = refresh_history(history, desired_index)
  let added = allocate_new(desired, index.by_id, index.occupied, [])?
  let updated = existing ++ added
  let extra = List.filter(updated, fn assignment -> assignment.live && assignment.slot == "extra" end)
  Ok(SlotPlan {
    history: updated,
    extra_field_ids: List.map(extra, fn assignment -> assignment.field.id end)
  })
end
