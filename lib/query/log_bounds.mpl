pub fn valid_project(project :: Int) -> Bool do
  project >= 1 && project <= 4294967295
end

pub fn valid_window(from_ns :: Int, until_ns :: Int) -> Bool do
  let span = 2592000000000000
  from_ns < until_ns && (from_ns > 9223372036854775807 - span || until_ns <= from_ns + span)
end

pub fn valid_page_size(limit :: Int) -> Bool do
  limit >= 1 && limit <= 200
end

pub fn valid_cursor(from_ns :: Int, until_ns :: Int, cursor_ns :: Int) -> Bool do
  cursor_ns >= from_ns && cursor_ns < until_ns
end

pub fn valid_filter_count(count :: Int) -> Bool do
  count >= 0 && count <= 16
end

pub fn valid_in_count(count :: Int) -> Bool do
  count >= 1 && count <= 16
end

pub fn valid_text_bytes(count :: Int) -> Bool do
  count >= 0 && count <= 256
end

pub fn valid_search_bytes(count :: Int) -> Bool do
  count >= 1 && count <= 256
end

pub fn valid_severity(severity :: Int) -> Bool do
  severity >= 0 && severity <= 255
end

pub fn valid_binding_budget(count :: Int) -> Bool do
  count >= 0 && count <= 6000
end

pub fn has_next_page(count :: Int, limit :: Int) -> Bool do
  count > limit
end

pub fn valid_response_count(count :: Int, array_count :: Int, limit :: Int) -> Bool do
  valid_page_size(limit) && count >= 0 && count == array_count && count <= limit + 1
end

pub fn valid_duration_amount(amount :: Int, ceiling :: Int) -> Bool do
  amount > 0 && amount <= ceiling
end

pub fn valid_timestamp_parts(seconds :: Int, fraction :: Int) -> Bool do
  fraction >= 0 && fraction <= 999999999 && seconds >= -9223372037 && seconds <= 9223372036
    && (seconds != -9223372037 || fraction >= 145224192)
    && (seconds != 9223372036 || fraction <= 854775807)
end

pub fn valid_relative_range(now_ns :: Int, span :: Int) -> Bool do
  span > 0 && now_ns >= -9223372036854775807 - 1 + span
end
