from OtlpRetry import should_retry

test("OTLP retries exactly the four retryable HTTP statuses while attempts remain") do
  for status in 100..600 do
    let eligible = case status do
      429 -> true
      502 -> true
      503 -> true
      504 -> true
      _ -> false
    end
    for (left, has_budget) in [(-1, false), (0, false), (1, true), (2, true), (9, true)] do
      let input = "#{status}/#{left}"
      assert_eq("#{input}: #{should_retry(status, left)}", "#{input}: #{eligible && has_budget}")
    end
  end
end

test("HTTP 200 is terminal for both full and partial success") do
  assert_eq(should_retry(200, 1), false)
  assert_eq(should_retry(200, 9), false)
end

test("invalid status codes never retry") do
  for status in [-1, 0, 99, 600, 1429] do
    assert_eq(should_retry(status, 1), false)
  end
end
