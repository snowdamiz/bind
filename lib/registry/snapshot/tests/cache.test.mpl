from RegistrySnapshot import needs_refresh, usable_cache_key

test("refresh only on a newer observation or a cold cache") do
  let maximum = 9223372036854775807
  let minimum = -9223372036854775807 - 1
  for (ready, observed, expected) in [
    (0, 1, true), (1, 1, false), (1, 2, true), (2, 1, false),
    (2, 7, true), (7, 7, false), (0, 0, false), (1, -1, false),
    (-1, 1, false), (minimum, maximum, false),
    (maximum - 1, maximum, true), (maximum, maximum, false)
  ] do
    assert_eq(needs_refresh(ready, observed), expected)
  end
end

test("cache hints require an exact scoped positive publication key") do
  let maximum = 9223372036854775807
  for (project, cached_project, version, expected) in [
    (1, 1, 1, true), (1, 2, 1, false), (2, 1, 1, false),
    (1, 1, 0, false), (1, 1, -1, false), (0, 0, 1, false),
    (-1, -1, 1, false), (4294967295, 4294967295, maximum, true),
    (4294967296, 4294967296, 1, false)
  ] do
    assert_eq(usable_cache_key(project, cached_project, version), expected)
  end
end
