from LogBounds import valid_project, valid_window, valid_page_size, valid_cursor, valid_filter_count, valid_in_count, valid_text_bytes, valid_search_bytes, valid_severity, valid_binding_budget, has_next_page, valid_response_count, valid_duration_amount, valid_timestamp_parts, valid_relative_range

test("project and severity match storage numeric ranges") do
  assert_eq(valid_project(1), true)
  assert_eq(valid_project(4294967295), true)
  assert_eq(valid_project(0), false)
  assert_eq(valid_project(4294967296), false)
  assert_eq(valid_severity(0), true)
  assert_eq(valid_severity(255), true)
  assert_eq(valid_severity(256), false)
end

test("history extent and cursor use half-open nanosecond bounds") do
  let min = -9223372036854775807 - 1
  let max = 9223372036854775807
  assert_eq(valid_window(0, 2592000000000000), true)
  assert_eq(valid_window(0, 2592000000000001), false)
  assert_eq(valid_window(min, max), false)
  assert_eq(valid_window(max - 1, max), true)
  assert_eq(valid_window(min, min + 1), true)
  assert_eq(valid_window(1, 1), false)
  assert_eq(valid_cursor(10, 20, 10), true)
  assert_eq(valid_cursor(10, 20, 19), true)
  assert_eq(valid_cursor(10, 20, 20), false)
end

test("log query and page budgets") do
  assert_eq(valid_page_size(1), true)
  assert_eq(valid_page_size(200), true)
  assert_eq(valid_page_size(201), false)
  assert_eq(valid_filter_count(0), true)
  assert_eq(valid_filter_count(16), true)
  assert_eq(valid_filter_count(17), false)
  assert_eq(valid_in_count(0), false)
  assert_eq(valid_in_count(16), true)
  assert_eq(valid_in_count(17), false)
  assert_eq(valid_text_bytes(0), true)
  assert_eq(valid_text_bytes(256), true)
  assert_eq(valid_text_bytes(257), false)
  assert_eq(valid_search_bytes(0), false)
  assert_eq(valid_search_bytes(256), true)
  assert_eq(valid_search_bytes(257), false)
  assert_eq(valid_binding_budget(6000), true)
  assert_eq(valid_binding_budget(6001), false)
  assert_eq(has_next_page(10, 10), false)
  assert_eq(has_next_page(11, 10), true)
end

test("page response count agrees with its bounded array") do
  assert_eq(valid_response_count(0, 0, 2), true)
  assert_eq(valid_response_count(3, 3, 2), true)
  assert_eq(valid_response_count(3, 2, 2), false)
  assert_eq(valid_response_count(4, 4, 2), false)
end

test("timestamp and relative duration boundaries fit signed nanoseconds") do
  let min = -9223372036854775807 - 1
  assert_eq(valid_duration_amount(1, 24), true)
  assert_eq(valid_duration_amount(25, 24), false)
  assert_eq(valid_timestamp_parts(-9223372037, 145224192), true)
  assert_eq(valid_timestamp_parts(-9223372037, 145224191), false)
  assert_eq(valid_timestamp_parts(9223372036, 854775807), true)
  assert_eq(valid_timestamp_parts(9223372036, 854775808), false)
  assert_eq(valid_relative_range(min + 1, 1), true)
  assert_eq(valid_relative_range(min, 1), false)
end
