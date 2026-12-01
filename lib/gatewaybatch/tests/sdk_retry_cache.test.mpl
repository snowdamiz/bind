from SdkRetryCache import SdkRetryCache, empty_retry_cache, empty_retry_cache_with_capacity, retry_key, recently_confirmed, record_write_result, remember_confirmation

fn batch_a() -> String = "083d32f5-5ab9-4058-be0a-1da1b2553ff3"

fn batch_b() -> String = "5282daf0-32a0-4709-aa4d-6da8fbd4ad7f"

fn scoped(project_id :: Int, batch_id :: String) -> String do
  case retry_key(project_id, batch_id) do
    Some(key) -> key
    None ->
      assert(false)
      ""
  end
end

fn check_size(cache :: SdkRetryCache, entries :: Int, confirmations :: Int) -> Unit do
  assert_eq(Map.size(cache.entries), entries)
  assert_eq(Queue.size(cache.order), confirmations)
  assert(Map.size(cache.entries) <= Queue.size(cache.order))
  assert(Queue.size(cache.order) <= cache.limit)
end

test("only a confirmed durable append can turn an unknown SDK retry into a hit") do
  let key = scoped(1, batch_a())
  let cache = empty_retry_cache()
  assert_eq(recently_confirmed(cache, key, 0), false)
  # Admission, a failed PUT, and an unresolved timeout provide no receipt.
  let failed = record_write_result(cache, key, false, 0)
  let uncertain = record_write_result(failed, key, false, 7)
  check_size(uncertain, 0, 0)
  assert_eq(recently_confirmed(uncertain, key, 7), false)
  # A successful append or a positively reconciled append can now be cached.
  let committed = record_write_result(uncertain, key, true, 10)
  assert_eq(recently_confirmed(committed, key, 10), true)
  assert_eq(recently_confirmed(committed, key, 11), true)
  check_size(committed, 1, 1)
  # No cached reply can extend the window; a fresh node has no receipt.
  assert_eq(recently_confirmed(empty_retry_cache(), key, 11), false)
  assert_eq(recently_confirmed(committed, key, 600000000010), false)
end

test("only the same authenticated project and canonical SDK UUID hit") do
  let key = scoped(1, batch_a())
  let uppercase = "083D32F5-5AB9-4058-BE0A-1DA1B2553FF3"
  assert_eq(retry_key(1, uppercase), Some("1/083d32f5-5ab9-4058-be0a-1da1b2553ff3"))
  assert_eq(scoped(1, uppercase), key)
  # Exercise the existing grouped-writer entry point as well.
  let cache = remember_confirmation(empty_retry_cache(), key, 42)
  assert_eq(recently_confirmed(cache, scoped(1, uppercase), 42), true)
  assert_eq(recently_confirmed(cache, scoped(2, batch_a()), 42), false)
  assert_eq(recently_confirmed(cache, scoped(1, batch_b()), 42), false)
  let second = record_write_result(cache, scoped(2, uppercase), true, 43)
  assert_eq(recently_confirmed(second, scoped(1, batch_a()), 43), true)
  assert_eq(recently_confirmed(second, scoped(2, batch_a()), 43), true)
  check_size(second, 2, 2)
end

test("invalid or unscoped identities never occupy the bounded cache") do
  for project in [-9223372036854775807 - 1, -1, 0, 4294967296, 9223372036854775807] do
    assert_eq(retry_key(project, batch_a()), None)
  end
  assert_eq(retry_key(4294967295, batch_a()),
    Some("4294967295/083d32f5-5ab9-4058-be0a-1da1b2553ff3"))
  for invalid_batch in ["", "not-a-uuid", "083d32f5-5ab9-4058-be0a-1da1b2553ffg",
    "083d32f5-5ab9-4058-be0a-1da1b2553ff3/", " 083d32f5-5ab9-4058-be0a-1da1b2553ff3"] do
    assert_eq(retry_key(1, invalid_batch), None)
  end
  for invalid_key in [batch_a(), "", "0/#{batch_a()}", "-1/#{batch_a()}", "01/#{batch_a()}",
    "+1/#{batch_a()}", "4294967296/#{batch_a()}", "1/2/#{batch_a()}",
    "1/083D32F5-5AB9-4058-BE0A-1DA1B2553FF3"] do
    let cache = record_write_result(empty_retry_cache(), invalid_key, true, 1)
    check_size(cache, 0, 0)
    assert_eq(recently_confirmed(cache, invalid_key, 1), false)
  end
end

test("confirmation TTL is exact and failed or cached retries do not refresh it") do
  let key = scoped(1, batch_a())
  let cache = remember_confirmation(empty_retry_cache(), key, 10)
  assert_eq(recently_confirmed(cache, key, 9), false)
  assert_eq(recently_confirmed(cache, key, 10), true)
  assert_eq(recently_confirmed(cache, key, 600000000009), true)
  let failed = record_write_result(cache, key, false, 600000000009)
  assert_eq(recently_confirmed(failed, key, 600000000009), true)
  assert_eq(recently_confirmed(failed, key, 600000000010), false)
  let late_failure = record_write_result(failed, key, false, 600000000011)
  assert_eq(recently_confirmed(late_failure, key, 600000000011), false)
  check_size(late_failure, 1, 1)
  let rechecked = record_write_result(late_failure, key, true, 600000000012)
  assert_eq(recently_confirmed(rechecked, key, 600000000012), true)
  assert_eq(recently_confirmed(rechecked, key, 1200000000011), true)
  assert_eq(recently_confirmed(rechecked, key, 1200000000012), false)
end

test("clock regressions and int64 boundaries never manufacture a receipt") do
  let key = scoped(1, batch_a())
  let minimum = -9223372036854775807 - 1
  let maximum = 9223372036854775807
  let invalid = record_write_result(empty_retry_cache(), key, true, minimum)
  check_size(invalid, 0, 0)
  assert_eq(recently_confirmed(invalid, key, maximum), false)
  let zero = record_write_result(empty_retry_cache(), key, true, 0)
  assert_eq(recently_confirmed(zero, key, minimum), false)
  assert_eq(recently_confirmed(zero, key, maximum), false)
  let near_max = record_write_result(empty_retry_cache(), key, true, maximum - 599999999999)
  assert_eq(recently_confirmed(near_max, key, maximum), true)
  let expires_at_max = record_write_result(empty_retry_cache(), key, true, maximum - 600000000000)
  assert_eq(recently_confirmed(expires_at_max, key, maximum), false)
  let maximum_stamp = record_write_result(empty_retry_cache(), key, true, maximum)
  assert_eq(recently_confirmed(maximum_stamp, key, maximum), true)
  assert_eq(recently_confirmed(maximum_stamp, key, minimum), false)
  let older = record_write_result(maximum_stamp, key, true, 1)
  let identical = record_write_result(older, key, true, maximum)
  check_size(identical, 1, 1)
  assert_eq(recently_confirmed(identical, key, maximum - 1), false)
  assert_eq(recently_confirmed(identical, key, maximum), true)
end

test("production capacity is 1250000 and custom capacities stay within bounds") do
  assert_eq(empty_retry_cache().limit, 1250000)
  for (requested, expected) in [(-1, 1), (0, 1), (1, 1), (2, 2),
    (1249999, 1249999), (1250000, 1250000), (1250001, 1250000), (9223372036854775807, 1250000)] do
    let cache = empty_retry_cache_with_capacity(requested)
    assert_eq(cache.limit, expected)
    check_size(cache, 0, 0)
  end
end

test("at capacity FIFO eviction is bounded and a failed write evicts nothing") do
  let a = scoped(1, batch_a())
  let b = scoped(1, batch_b())
  let c = scoped(2, batch_a())
  let one = record_write_result(empty_retry_cache_with_capacity(2), a, true, 0)
  let two = record_write_result(one, b, true, 1)
  check_size(two, 2, 2)
  assert_eq(recently_confirmed(two, a, 1), true)
  let failed = record_write_result(two, c, false, 2)
  check_size(failed, 2, 2)
  assert_eq(recently_confirmed(failed, a, 2), true)
  assert_eq(recently_confirmed(failed, c, 2), false)
  let three = record_write_result(failed, c, true, 3)
  check_size(three, 2, 2)
  assert_eq(recently_confirmed(three, a, 3), false)
  assert_eq(recently_confirmed(three, b, 3), true)
  assert_eq(recently_confirmed(three, c, 3), true)
end

test("evicting an obsolete FIFO timestamp preserves the newer durable confirmation") do
  let a = scoped(1, batch_a())
  let b = scoped(1, batch_b())
  let c = scoped(2, batch_a())
  let d = scoped(2, batch_b())
  let one = record_write_result(empty_retry_cache_with_capacity(2), a, true, 0)
  let two = record_write_result(one, b, true, 1)
  assert_eq(recently_confirmed(two, b, 600000000001), false)
  let renewed = record_write_result(two, b, true, 600000000002)
  check_size(renewed, 1, 2)
  let same = record_write_result(renewed, b, true, 600000000002)
  check_size(same, 1, 2)
  let inserted = record_write_result(same, c, true, 600000000003)
  check_size(inserted, 2, 2)
  assert_eq(recently_confirmed(inserted, b, 600000000003), true)
  assert_eq(recently_confirmed(inserted, c, 600000000003), true)
  let evicted = record_write_result(inserted, d, true, 600000000004)
  check_size(evicted, 2, 2)
  assert_eq(recently_confirmed(evicted, b, 600000000004), false)
  assert_eq(recently_confirmed(evicted, c, 600000000004), true)
  assert_eq(recently_confirmed(evicted, d, 600000000004), true)
end

test("single-entry cache permits an expired identity to be confirmed again") do
  let key = scoped(1, batch_a())
  let initial = record_write_result(empty_retry_cache_with_capacity(1), key, true, 0)
  assert_eq(recently_confirmed(initial, key, 600000000000), false)
  let next = record_write_result(initial, key, true, 600000000000)
  check_size(next, 1, 1)
  assert_eq(recently_confirmed(next, key, 600000000000), true)
end
