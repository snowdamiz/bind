from OauthPolicy import state_lifetime_seconds, primary_email_allowed, subject_allowed, identity_consistent, single_identity_write, return_input_allowed, return_decoded_allowed
from OauthForm import encode_component, decode_query, local_return_path

test("normal OAuth policy") do
  assert_eq(state_lifetime_seconds(), 600)
  assert(primary_email_allowed(true, true, 18, true))
  assert(subject_allowed(427))
  assert(identity_consistent(true))
  assert(single_identity_write(1))
  assert(return_input_allowed(24, true, true))
  assert(return_decoded_allowed(true, true))
end

test("normal OAuth URL representation") do
  assert_eq(encode_component("https://example.test/callback"), "https%3A%2F%2Fexample.test%2Fcallback")
  assert_eq(decode_query("fixture%20code"), Ok("fixture code"))
  assert_eq(local_return_path("/org/project/logs?filter=a%2Bb#top"), "/org/project/logs?filter=a%2Bb#top")
end
