from GateRules import ordinal, object_key, valid_gate_ordinal

test("The bulk gate accepts exactly ordinals one to one thousand, excluding the listing anchor") do
  for index in [-9223372036854775807 - 1, -1, 0, 1001, 9223372036854775807] do
    assert(!valid_gate_ordinal(index))
  end
  for index in [1, 2, 999, 1000] do
    assert(valid_gate_ordinal(index))
  end
end

test("Six-digit gate ordinals sort by increasing index and preserve the prefix") do
  assert_eq(ordinal(0), "000000")
  assert_eq(ordinal(1), "000001")
  assert_eq(ordinal(9), "000009")
  assert_eq(ordinal(10), "000010")
  assert_eq(ordinal(999), "000999")
  assert_eq(ordinal(1000), "001000")
  assert_eq(object_key("prefix +%&?/café/", 1), "prefix +%&?/café/000001.bin")
  for index in 0..1000 do
    assert(object_key("prefix/", index) < object_key("prefix/", index + 1))
  end
end
