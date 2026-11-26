from Session import (
  allow_browser_mutation,
  clear_session_cookie,
  matches_app_origin,
  read_session_cookie
)

test("cross-site POST and missing or opaque origins are rejected") do
  let app = "https://app.bind.test"
  let json_type = Some("application/json; charset=utf-8")
  assert(allow_browser_mutation(app, Some(app), json_type))
  assert(!allow_browser_mutation(app, Some("https://other.example"), json_type))
  assert(!allow_browser_mutation(app, Some("https://other.bind.test"), json_type))
  assert(!allow_browser_mutation(app, Some("https://app.bind.test.evil.example"), json_type))
  assert(!allow_browser_mutation(app, Some("null"), json_type))
  assert(!allow_browser_mutation(app, None, json_type))
  assert(!matches_app_origin("null", Some("null")))
end

test("browser writes require JSON") do
  let app = "https://app.bind.test"
  assert(allow_browser_mutation(app, Some(app), Some("Application/JSON")))
  assert(!allow_browser_mutation(app, Some(app), Some("text/plain")))
  assert(!allow_browser_mutation(app, Some(app), Some("application/jsonx")))
  assert(!allow_browser_mutation(app, Some(app), Some("application/json, text/plain")))
  assert(!allow_browser_mutation(app, Some(app), Some("")))
  assert(!allow_browser_mutation(app, Some(app), None))
end

test("session cookie parsing rejects ambiguous or malformed values") do
  let token = Crypto.sha256_hex(Bytes.from_utf8("Bind cookie parser fixture"))
  let cookie = "__Host-bind_session=#{token}"
  assert_eq(read_session_cookie(Some("other=1; #{cookie}; another=2")), Some(token))
  assert_eq(read_session_cookie(Some("#{cookie}; __Host-bind_session=invalid")), None)
  assert_eq(read_session_cookie(Some("__Host-bind_session=#{String.to_upper(token)}")), None)
  assert_eq(read_session_cookie(Some("__Host-bind_session=bad")), None)
  assert_eq(read_session_cookie(Some("bind_session=#{token}")), None)
  assert_eq(read_session_cookie(None), None)
  assert_eq(clear_session_cookie(),
    "__Host-bind_session=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax")
end
