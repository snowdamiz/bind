from SessionPolicy import (
  absolute_seconds,
  idle_seconds,
  sign_in_window_seconds,
  sign_in_limit,
  credential_hex_length,
  origin_allowed,
  browser_mutation_allowed,
  csrf_candidate_allowed,
  cookie_max_age,
  attempt_admitted
)

test("elapsed-time policies agree with the product contract") do
  assert_eq(absolute_seconds(), 5184000)
  assert_eq(idle_seconds(), 1209600)
  assert_eq(sign_in_window_seconds(), 600)
  assert_eq(sign_in_limit(), 10)
end

test("cookie lifetime is bounded before serialization") do
  assert_eq(cookie_max_age(-1), 0)
  assert_eq(cookie_max_age(0), 0)
  assert_eq(cookie_max_age(1), 1)
  assert_eq(cookie_max_age(5183999), 5183999)
  assert_eq(cookie_max_age(5184000), 5184000)
  assert_eq(cookie_max_age(5184001), 5184000)
  assert_eq(cookie_max_age(9223372036854775807), 5184000)
end

test("origin and browser mutation policies require all conditions") do
  assert(!origin_allowed(false, false))
  assert(!origin_allowed(false, true))
  assert(!origin_allowed(true, false))
  assert(origin_allowed(true, true))
  assert(!browser_mutation_allowed(false, false, false))
  assert(!browser_mutation_allowed(false, false, true))
  assert(!browser_mutation_allowed(false, true, false))
  assert(!browser_mutation_allowed(false, true, true))
  assert(!browser_mutation_allowed(true, false, false))
  assert(!browser_mutation_allowed(true, false, true))
  assert(!browser_mutation_allowed(true, true, false))
  assert(browser_mutation_allowed(true, true, true))
end

test("credential and CSRF lengths are exact scalar policies") do
  assert(!credential_hex_length(-1))
  assert(!credential_hex_length(0))
  assert(!credential_hex_length(63))
  assert(credential_hex_length(64))
  assert(!credential_hex_length(65))
  assert(!csrf_candidate_allowed(false, 64))
  assert(!csrf_candidate_allowed(true, 63))
  assert(csrf_candidate_allowed(true, 64))
  assert(!csrf_candidate_allowed(true, 65))
end

test("only one committed bucket update is an admitted attempt") do
  assert(!attempt_admitted(-1))
  assert(!attempt_admitted(0))
  assert(attempt_admitted(1))
  assert(!attempt_admitted(2))
end
