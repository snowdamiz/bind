import Slots
from Slots import Field, Assignment, SlotPlan

fn field(id :: String, name :: String, field_type :: String, role :: String) -> Field do
  Field { id: "fld_" <> id, name: name, field_type: field_type, unit: None, entity_role: role }
end

fn numbered_fields(kind :: String, count :: Int) -> List<Field> do
  for index in 0..count do
    field("#{kind}#{index}", "#{kind}_#{index}", kind, "none")
  end
end

fn column(prefix :: String, index :: Int) -> String do
  if index < 10 do
    prefix <> "0#{index}"
  else
    prefix <> "#{index}"
  end
end

fn find(history :: List<Assignment>, id :: String) -> Assignment do
  case history do
    [] -> panic("missing assignment for " <> id)
    current :: rest ->
      if current.field.id == id do
        current
      else
        find(rest, id)
      end
  end
end

fn slots(history :: List<Assignment>) -> List<String> do
  List.map(history, fn assignment -> assignment.slot end)
end

fn snapshot(history :: List<Assignment>) -> List<(String, String, String, Bool)> do
  for assignment in history do
    (assignment.field.id, assignment.field.name, assignment.slot, assignment.live)
  end
end

fn verify(result :: Unit!String) do
  case result do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end

fn expect_error(history :: List<Assignment>, desired :: List<Field>, reason :: String) do
  case Slots.assign_slots(history, desired) do
    Ok(_) -> panic("invalid publication was accepted")
    Err(error) -> assert_eq(error, reason)
  end
end

test("section 5 example and first string entity fields use the reserved slots") do
  verify(check_example())
end

fn check_example() -> Unit!String do
  let amount = field("amount", "amount_usd", "float", "none")
  let duration = field("duration", "duration_ms", "int", "none")
  let fields = [field("order", "order_id", "string", "none"),
    %{amount | unit: Some("USD")},
    %{duration | unit: Some("ms")},
    field("user", "user_id", "string", "user"),
    field("account", "organization_id", "string", "account"),
    field("otherUser", "secondary_user", "string", "user"),
    field("otherAccount", "secondary_account", "enum", "account"),
    field("numericUser", "numeric_user_id", "int", "user"),
    field("state", "state", "enum", "none"),
    field("json", "attributes", "json", "none")]
  let plan = Slots.assign_slots([], fields)?
  assert_eq(slots(plan.history), ["s01", "f01", "i01", "actor", "account", "s02", "s03", "i02", "s04", "extra"])
  assert_eq(plan.extra_field_ids, ["fld_json"])
  assert_eq(Slots.extra_key(find(plan.history, "fld_json")), Some("fld_json"))
  assert_eq(Slots.extra_key(find(plan.history, "fld_user")), None)
  Ok(())
end

test("every typed column has exactly its section 6 capacity and overflows at the next field") do
  verify(check_capacities())
end

fn check_family(kind :: String, prefix :: String, capacity :: Int) -> Unit!String do
  let fields = numbered_fields(kind, capacity + 2)
  let plan = Slots.assign_slots([], fields)?
  let columns = for index in 0..capacity do
    column(prefix, index + 1)
  end
  assert_eq(slots(plan.history), columns ++ ["extra", "extra"])
  let first_extra = List.get(fields, capacity)
  let second_extra = List.get(fields, capacity + 1)
  assert_eq(plan.extra_field_ids, [first_extra.id, second_extra.id])
  assert_eq(Slots.extra_key(find(plan.history, first_extra.id)), Some(first_extra.id))
  assert_eq(Slots.extra_key(find(plan.history, second_extra.id)), Some(second_extra.id))
  Ok(())
end

fn check_capacities() -> Unit!String do
  check_family("string", "s", 24)?
  check_family("enum", "s", 24)?
  check_family("int", "i", 12)?
  check_family("float", "f", 12)?
  check_family("bool", "b", 4)?
  check_family("timestamp", "t", 4)?
  let mixed = numbered_fields("string", 23) ++ numbered_fields("enum", 2) ++ [
    field("actor", "user_id", "string", "user"),
    field("account", "account_id", "string", "account"),
    field("secondActor", "user_parent", "string", "user"),
    field("secondAccount", "account_parent", "string", "account"),
    field("enumUser", "user_kind", "enum", "user"),
    field("enumAccount", "account_kind", "enum", "account")]
  let plan = Slots.assign_slots([], mixed)?
  assert_eq(find(plan.history, "fld_enum0").slot, "s24")
  assert_eq(find(plan.history, "fld_enum1").slot, "extra")
  assert_eq(find(plan.history, "fld_actor").slot, "actor")
  assert_eq(find(plan.history, "fld_account").slot, "account")
  assert_eq(plan.extra_field_ids, ["fld_enum1", "fld_secondActor", "fld_secondAccount",
    "fld_enumUser", "fld_enumAccount"])
  Ok(())
end

test("first entity fields require string while their dedicated slot is free") do
  verify(check_primary_types())
end

fn check_primary_types() -> Unit!String do
  let user = field("user", "user_id", "int", "user")
  let account = field("account", "account_id", "float", "account")
  let normalized_user = %{user | field_type: "string"}
  let normalized_account = %{account | field_type: "string"}
  let later_user = field("laterUser", "later_user", "string", "user")
  let later_account = field("laterAccount", "later_account", "string", "account")
  let user_only = Slots.assign_slots([], [normalized_user])?
  let account_only = Slots.assign_slots([], [normalized_account])?
  # A later eligible field does not excuse an invalid first primary, and
  # reserving one role's dedicated column does not reserve the other.
  for kind in ["enum", "int", "float", "bool", "timestamp", "json"] do
    let invalid_user = %{user | field_type: kind}
    let invalid_account = %{account | field_type: kind}
    let user_error = "primary user field requires string: fld_user"
    let account_error = "primary account field requires string: fld_account"
    expect_error([], [invalid_user], user_error)
    expect_error([], [invalid_account], account_error)
    expect_error([], [invalid_user, later_user], user_error)
    expect_error([], [invalid_account, later_account], account_error)
    expect_error([], [normalized_account, invalid_user], user_error)
    expect_error([], [normalized_user, invalid_account], account_error)
    expect_error(account_only.history, [invalid_user], user_error)
    expect_error(user_only.history, [invalid_account], account_error)
  end
  let numeric_user = field("secondaryUser", "secondary_user_id", "int", "user")
  let numeric_account = field("secondaryAccount", "secondary_account_id", "float", "account")
  let enum_user = field("enumUser", "user_kind", "enum", "user")
  let enum_account = field("enumAccount", "account_kind", "enum", "account")
  let primaries = [normalized_user, normalized_account]
  let secondaries = [numeric_user, numeric_account, enum_user, enum_account]
  let first = Slots.assign_slots([], primaries ++ secondaries)?
  assert_eq(slots(first.history), ["actor", "account", "i01", "f01", "s01", "s02"])
  assert_eq(first.extra_field_ids, [])
  # Retired dedicated owners still reserve the role; newly allocated enums
  # and numeric fields are secondary even when no primary is still live.
  let primary_plan = Slots.assign_slots([], primaries)?
  let retired = Slots.assign_slots(primary_plan.history, [])?
  let later = Slots.assign_slots(retired.history, secondaries)?
  assert_eq(snapshot(later.history), [("fld_user", "user_id", "actor", false),
    ("fld_account", "account_id", "account", false),
    ("fld_secondaryUser", "secondary_user_id", "i01", true),
    ("fld_secondaryAccount", "secondary_account_id", "f01", true),
    ("fld_enumUser", "user_kind", "s01", true),
    ("fld_enumAccount", "account_kind", "s02", true)])
  assert_eq(later.extra_field_ids, [])
  Ok(())
end

test("dedicated slot owners cannot change to an incompatible entity role, even after retirement") do
  verify(check_dedicated_roles())
end

test("ordinary historical fields cannot become the first primary without a new slot") do
  verify(check_historical_primary())
end

fn check_historical_primary() -> Unit!String do
  for role in ["user", "account"] do
    for kind in ["string", "enum", "int", "float"] do
      let ordinary = field("ordinary", "ordinary_id", kind, "none")
      let first = Slots.assign_slots([], [ordinary])?
      let retired = Slots.assign_slots(first.history, [])?
      let promoted = %{ordinary | entity_role: role}
      let primary = field("newPrimary", "primary_id", "string", role)
      for history in [first.history, retired.history] do
        let error = "historical field cannot become primary " <> role <> ": fld_ordinary"
        expect_error(history, [promoted], error)
        expect_error(history, [promoted, primary], error)
        let result = Slots.assign_slots(history, [primary, promoted])?
        assert_eq(find(result.history, "fld_ordinary").slot, find(first.history, "fld_ordinary").slot)
        assert_eq(find(result.history, "fld_ordinary").field.entity_role, "none")
        let expected = if role == "user" do "actor" else "account" end
        assert_eq(find(result.history, "fld_newPrimary").slot, expected)
        let replayed = Slots.assign_slots(result.history, [promoted, primary])?
        assert_eq(snapshot(replayed.history), snapshot(result.history))
        assert_eq(find(replayed.history, "fld_ordinary").field.entity_role, "none")
      end
    end
  end
  Ok(())
end

fn check_dedicated_roles() -> Unit!String do
  let user = field("user", "user_id", "string", "user")
  let account = field("account", "account_id", "string", "account")
  let secondary = field("secondary", "secondary_user", "int", "user")
  let first = Slots.assign_slots([], [user, account, secondary])?
  let retired = Slots.assign_slots(first.history, [])?
  # Even a correctly classified legacy enum on a dedicated column is
  # incompatible with the public and persistent storage contracts.
  let enum_user = %{user | field_type: "enum"}
  let enum_account = %{account | field_type: "enum"}
  for live in [true, false] do
    expect_error([Assignment { field: enum_user, slot: "actor", live: live }],
      [], "invalid historical slot for fld_user: actor")
    expect_error([Assignment { field: enum_account, slot: "account", live: live }],
      [], "invalid historical slot for fld_account: account")
  end
  for history in [first.history, retired.history] do
    for role in ["none", "account"] do
      expect_error(history, [%{user | entity_role: role}, account], "entity role incompatible with historical slot actor: fld_user")
    end
    for role in ["none", "user"] do
      expect_error(history, [user, %{account | entity_role: role}], "entity role incompatible with historical slot account: fld_account")
    end
  end
  # Renames with compatible roles are valid. A non-dedicated field also
  # permits semantic reclassification without changing its allocation role.
  let restored = Slots.assign_slots(retired.history, [%{user | name: "person_id"},
    %{account | name: "organization_id"}, %{secondary | entity_role: "account"}])?
  assert_eq(snapshot(restored.history), [("fld_user", "person_id", "actor", true),
    ("fld_account", "organization_id", "account", true), ("fld_secondary", "secondary_user", "i01", true)])
  let assignment = find(restored.history, "fld_secondary")
  assert_eq(assignment.field.entity_role, "user")
  Ok(())
end

test("rename, retirement and reactivation never rewrite a field's storage") do
  verify(check_retirement())
end

fn check_retirement() -> Unit!String do
  let primary = field("user", "user_id", "string", "user")
  let ordinary = field("session", "session_id", "string", "none")
  let first = Slots.assign_slots([], [primary, ordinary])?
  let renamed = %{primary | name: "person_id"}
  let secondary = field("secondary", "new_user", "string", "user")
  let second = Slots.assign_slots(first.history, [renamed, secondary])?
  assert_eq(snapshot(first.history), [("fld_user", "user_id", "actor", true), ("fld_session", "session_id", "s01", true)])
  assert_eq(snapshot(second.history), [("fld_user", "person_id", "actor", true),
    ("fld_session", "session_id", "s01", false), ("fld_secondary", "new_user", "s02", true)])
  let removed = Slots.assign_slots(second.history, [])?
  assert_eq(List.length(removed.history), 3)
  assert_eq(List.length(List.filter(removed.history, fn entry -> entry.live end)), 0)
  let new_user = field("next", "another_user", "string", "user")
  let new_account = field("acct", "acct_id", "string", "account")
  let third = Slots.assign_slots(removed.history, [new_user, new_account, ordinary, renamed])?
  assert_eq(find(third.history, "fld_next").slot, "s03")
  assert_eq(find(third.history, "fld_acct").slot, "account")
  assert_eq(find(third.history, "fld_session").slot, "s01")
  assert_eq(find(third.history, "fld_user").slot, "actor")
  let restored = find(third.history, "fld_session")
  let old_secondary = find(third.history, "fld_secondary")
  assert(restored.live)
  assert(!old_secondary.live)
  Ok(())
end

test("retirement keeps exhausted slots reserved, including the extra field's original key") do
  verify(check_exhausted())
end

fn check_exhausted() -> Unit!String do
  let first = Slots.assign_slots([], numbered_fields("bool", 5))?
  let retired = Slots.assign_slots(first.history, [])?
  assert_eq(retired.extra_field_ids, [])
  let overflowed = field("bool4", "renamed_flag", "bool", "none")
  let replacement = field("replacement", "new_flag", "bool", "none")
  let final = Slots.assign_slots(retired.history, [replacement, overflowed])?
  assert_eq(find(final.history, "fld_replacement").slot, "extra")
  assert_eq(find(final.history, "fld_bool4").slot, "extra")
  assert_eq(final.extra_field_ids, ["fld_bool4", "fld_replacement"])
  assert_eq(Slots.extra_key(find(final.history, "fld_bool4")), Some("fld_bool4"))
  Ok(())
end

test("type and unit changes require fresh IDs, with unique names for overlapping versions") do
  verify(check_evolution())
end

fn check_evolution() -> Unit!String do
  let old = field("elapsed", "duration_ms", "int", "none")
  let old = %{old | unit: Some("ms")}
  let first = Slots.assign_slots([], [old])?
  let new_type = %{old | field_type: "float"}
  let new_unit = %{old | unit: Some("s")}
  let no_unit = %{old | unit: None}
  for changed in [new_type, new_unit, no_unit] do
    expect_error(first.history, [changed], "type or unit change requires a new field ID: fld_elapsed")
  end
  let retired = Slots.assign_slots(first.history, [])?
  expect_error(retired.history, [new_unit], "type or unit change requires a new field ID: fld_elapsed")
  let updated = %{new_unit | id: "fld_elapsedSeconds"}
  let second = Slots.assign_slots(first.history, [updated])?
  assert_eq(snapshot(second.history), [("fld_elapsed", "duration_ms", "i01", false),
    ("fld_elapsedSeconds", "duration_ms", "i02", true)])
  # Overlapping old/new parser versions cannot expose two fields under one
  # event-type name. An explicit, stable historical alias keeps the old ID.
  expect_error(first.history, [old, updated], "duplicate requested field name: duration_ms")
  let aliased = %{old | name: "legacy_duration"}
  let typed = %{new_type | id: "fld_elapsedDouble", name: "duration_double"}
  let both = Slots.assign_slots(first.history, [aliased, updated, typed])?
  assert_eq(snapshot(both.history), [("fld_elapsed", "legacy_duration", "i01", true),
    ("fld_elapsedSeconds", "duration_ms", "i02", true), ("fld_elapsedDouble", "duration_double", "f01", true)])
  let replayed = Slots.assign_slots(both.history, [updated, typed, aliased])?
  assert_eq(snapshot(replayed.history), snapshot(both.history))
  let retired_old = Slots.assign_slots(both.history, [updated, typed])?
  assert_eq(snapshot(retired_old.history), [("fld_elapsed", "legacy_duration", "i01", false),
    ("fld_elapsedSeconds", "duration_ms", "i02", true), ("fld_elapsedDouble", "duration_double", "f01", true)])
  Ok(())
end

test("malformed requests and corrupt history are rejected before any allocation") do
  verify(check_validation())
end

fn check_validation() -> Unit!String do
  let one = field("one1", "first", "int", "none")
  let two = field("two2", "second", "int", "none")
  let initial = Slots.assign_slots([], [one, two])?
  let first = List.get(initial.history, 0)
  let second = List.get(initial.history, 1)
  expect_error([], [one, one], "duplicate requested field ID: fld_one1")
  expect_error([], [one, %{two | name: "first"}], "duplicate requested field name: first")
  expect_error([], [%{one | name: " "}], "invalid field name for fld_one1")
  expect_error([], [%{one | name: " x"}], "invalid field name for fld_one1")
  expect_error([], [%{one | name: "a\0b"}], "invalid field name for fld_one1")
  expect_error([], [%{one | field_type: "decimal"}], "invalid field type for fld_one1")
  expect_error([], [%{one | entity_role: "team"}], "invalid entity role for fld_one1")
  expect_error([], [%{one | unit: Some("")}], "invalid field unit for fld_one1")
  let unicode_field = %{one | name: "é"}
  let unicode_plan = Slots.assign_slots([], [unicode_field])?
  assert_eq(slots(unicode_plan.history), ["i01"])
  expect_error([first, %{first | live: false}], [], "duplicate historical field ID: fld_one1")
  expect_error([first, %{second | slot: "i01", live: false}], [], "reused historical slot: i01")
  expect_error([%{first | live: false}, %{second | slot: "i01", live: false}], [], "reused historical slot: i01")
  let duplicate_name = %{two | name: "first"}
  expect_error([first, %{second | field: duplicate_name}], [], "duplicate live historical field name: first")
  for invalid in ["i00", "i13", "f01", "I01", "actor", "account", "extra[fld_one1]", "unknown"] do
    expect_error([%{first | slot: invalid}], [], "invalid historical slot for fld_one1: " <> invalid)
  end
  let unlinked = field("other", "other", "string", "none")
  expect_error([Assignment { field: unlinked, slot: "actor", live: false }], [], "invalid historical slot for fld_other: actor")
  let extra = [Assignment { field: one, slot: "extra", live: true }, Assignment { field: two, slot: "extra", live: true }]
  let plan = Slots.assign_slots(extra, [one, two])?
  assert_eq(plan.extra_field_ids, ["fld_one1", "fld_two2"])
  assert_eq(slots(plan.history), ["extra", "extra"])
  Ok(())
end

test("field IDs require the public prefix and 4 to 64 ASCII alphanumerics in requests and history") do
  verify(check_field_ids())
end

fn check_field_ids() -> Unit!String do
  let minimum = field("09AZ", "first", "int", "none")
  let maximum = field(String.repeat("09AZazxY", 8), "second", "json", "none")
  let max_id = maximum.id
  let plan = Slots.assign_slots([], [minimum, maximum])?
  assert_eq(slots(plan.history), ["i01", "extra"])
  assert_eq(plan.extra_field_ids, [max_id])
  assert_eq(Slots.extra_key(find(plan.history, max_id)), Some(max_id))
  let replay = Slots.assign_slots(plan.history, [minimum, maximum])?
  assert_eq(snapshot(replay.history), snapshot(plan.history))
  # Reject out-of-range lengths, incorrect prefixes, and non-alphanumeric
  # suffix bytes even when the suffix length alone would be valid.
  let invalid_ids = ["09AZazxY", "FLD_09AZ", "fld-09AZ", "fld_", "fld_123",
    "fld_" <> String.repeat("A", 65), "fld_09AZ\n"]
    ++ List.map(["/", ":", "@", "[", "`", "{", "_", "-", ".", " ", "\t", "\n", "\0",
      "é", "９", "🙂"], fn ch -> "fld_a0Z" <> ch end)
  for id in invalid_ids do
    let invalid = %{minimum | id: id}
    let reason = "invalid field ID: " <> id
    expect_error([], [invalid], reason)
    for live in [true, false] do
      expect_error([Assignment { field: invalid, slot: "i01", live: live }], [], reason)
    end
  end
  Ok(())
end

test("allocation is deterministic in declaration order and idempotent on replay") do
  verify(check_determinism())
end

fn check_determinism() -> Unit!String do
  let a = field("aaaa", "a", "string", "user")
  let b = field("bbbb", "b", "string", "user")
  let c = field("cccc", "c", "string", "none")
  let d = field("dddd", "d", "string", "none")
  let first = Slots.assign_slots([], [b, a])?
  assert_eq(slots(first.history), ["actor", "s01"])
  let same = Slots.assign_slots([], [b, a])?
  assert_eq(snapshot(first.history), snapshot(same.history))
  let reversed = Slots.assign_slots([], [a, b])?
  assert_eq(find(reversed.history, "fld_aaaa").slot, "actor")
  let second = Slots.assign_slots(first.history, [c, a, b, d])?
  let other_history = Slots.assign_slots(List.reverse(first.history), [c, a, b, d])?
  for entry in second.history do
    assert_eq(find(other_history.history, entry.field.id).slot, entry.slot)
  end
  let replayed = Slots.assign_slots(second.history, [d, b, a, c])?
  assert_eq(snapshot(replayed.history), snapshot(second.history))
  assert_eq(replayed.extra_field_ids, second.extra_field_ids)
  Ok(())
end

# A generated property test (fixed seeds, no external RNG): exercise mixed
# families and roles across many successive publications and removals.
fn generated_fields(seed :: Int, generation :: Int) -> List<Field> do
  let kinds = ["string", "enum", "int", "float", "bool", "timestamp", "json"]
  let roles = ["none", "user", "account"]
  for index in 0..(9 + seed % 13) do
    let ordinal = seed * 31 + generation * 17 + index * 11
    # Seed both primaries in the initial publication, then exercise the
    # original mixed-type/role generator. Retirement never frees a primary.
    let kind = if generation == 0 && index < 2 do
      "string"
    else
      List.get(kinds, (ordinal * 13 + index / 3) % 7)
    end
    let role = if generation == 0 && index < 2 do
      List.get(roles, index + 1)
    else
      List.get(roles, (ordinal + index / 2) % 3)
    end
    field("g#{seed}v#{generation}i#{index}", "name_#{generation}_#{index}", kind, role)
  end
end

fn check_unique_slots(history :: List<Assignment>) do
  for entry in history do
    let same_id = List.filter(history, fn other -> entry.field.id == other.field.id end)
    assert_eq(List.length(same_id), 1)
    if entry.slot != "extra" do
      # Stronger than the required no-two-live-fields property: no retired
      # owner can ever share a physical column with another field either.
      let owners = List.filter(history, fn other -> other.slot == entry.slot end)
      assert_eq(List.length(owners), 1)
      if entry.slot == "actor" do
        assert_eq(entry.field.field_type, "string")
        assert_eq(entry.field.entity_role, "user")
      else if entry.slot == "account" do
        assert_eq(entry.field.field_type, "string")
        assert_eq(entry.field.entity_role, "account")
      end
    else
      assert_eq(Slots.extra_key(entry), Some(entry.field.id))
    end
  end
end

fn generated_publications(seed :: Int, generation :: Int, history :: List<Assignment>) -> Unit!String do
  if generation == 9 do
    return Ok(())
  end
  # Keep some live fields, retire others, and occasionally restore an older
  # field. New fields never reuse historical IDs or names.
  let survivors = List.filter(history,
    fn entry -> (String.length(entry.field.id) + String.length(entry.field.name) + seed + generation) % 3 == 0 end)
  let desired = List.map(survivors, fn entry -> entry.field end) ++ generated_fields(seed, generation)
  let plan = Slots.assign_slots(history, desired)?
  assert_eq(List.length(plan.history), List.length(history) + 9 + seed % 13)
  assert_eq(find(plan.history, "fld_g#{seed}v0i0").slot, "actor")
  assert_eq(find(plan.history, "fld_g#{seed}v0i1").slot, "account")
  check_unique_slots(plan.history)
  for previous in history do
    let updated = find(plan.history, previous.field.id)
    assert_eq(updated.slot, previous.slot)
    assert_eq(updated.field.entity_role, previous.field.entity_role)
    assert_eq(Slots.extra_key(updated), Slots.extra_key(previous))
  end
  let desired_ids = List.map(desired, fn entry -> entry.id end)
  for entry in plan.history do
    assert_eq(entry.live, List.contains(desired_ids, entry.field.id))
  end
  let expected_extra = List.filter(plan.history, fn entry -> entry.live && entry.slot == "extra" end)
  assert_eq(plan.extra_field_ids, List.map(expected_extra, fn entry -> entry.field.id end))
  let replay = Slots.assign_slots(plan.history, desired)?
  assert_eq(snapshot(replay.history), snapshot(plan.history))
  generated_publications(seed, generation + 1, plan.history)
end

test("generated histories preserve exclusive slots and stable field keys across publications") do
  for seed in 0..24 do
    verify(generated_publications(seed, 0, []))
  end
end
