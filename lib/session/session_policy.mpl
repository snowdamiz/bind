# Scalar policy shared by the session implementation and its compiled tests.
# PostgreSQL still owns the atomic time-window checks and mutations.

pub fn absolute_seconds() -> Int do
  5_184_000
end

pub fn idle_seconds() -> Int do
  1_209_600
end

pub fn sign_in_window_seconds() -> Int do
  600
end

pub fn sign_in_limit() -> Int do
  10
end

pub fn credential_hex_length(length :: Int) -> Bool do
  length == 64
end

pub fn origin_allowed(configured :: Bool, exact_match :: Bool) -> Bool do
  configured && exact_match
end

pub fn browser_mutation_allowed(origin_ok :: Bool, json_media :: Bool, single_media :: Bool) -> Bool do
  origin_ok && json_media && single_media
end

# A candidate must meet the browser policy and tag length before comparing
# the actual tag with Bytes.secure_equals in Session.
pub fn csrf_candidate_allowed(browser_ok :: Bool, token_length :: Int) -> Bool do
  browser_ok && credential_hex_length(token_length)
end

# Rotating a session never creates a longer Max-Age than its original
# lifetime, and a subsecond or elapsed remaining lifetime clears the cookie.
pub fn cookie_max_age(remaining_seconds :: Int) -> Int do
  if remaining_seconds <= 0 do
    0
  else if remaining_seconds > absolute_seconds() do
    absolute_seconds()
  else
    remaining_seconds
  end
end

# An atomic INSERT/UPDATE records one accepted confirmation. Any other
# affected-row count is not admission.
pub fn attempt_admitted(affected_rows :: Int) -> Bool do
  affected_rows == 1
end
