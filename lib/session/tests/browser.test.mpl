from Session import (
  AuthenticatedSession,
  allow_browser_mutation,
  allow_session_mutation,
  clear_session_cookie,
  matches_app_origin,
  read_session_cookie
)

test("browser transport accepts only the configured origin") do
  let app = "https://app.bind.test"
  let json_type = Some("application/json; charset=utf-8")
  assert(allow_browser_mutation(app, Some(app), json_type))
  assert(!allow_browser_mutation(app, Some("https://other.example"), json_type))
  assert(!allow_browser_mutation(app, Some("https://other.bind.test"), json_type))
  assert(!allow_browser_mutation(app, Some("null"), json_type))
  assert(!allow_browser_mutation(app, None, json_type))
  assert(!matches_app_origin("", None))
  assert(!matches_app_origin("null", Some("null")))
end

test("browser writes require JSON") do
  let app = "https://app.bind.test"
  assert(allow_browser_mutation(app, Some(app), Some("Application/JSON")))
  assert(!allow_browser_mutation(app, Some(app), Some("text/plain")))
  assert(!allow_browser_mutation(app, Some(app), Some("")))
  assert(!allow_browser_mutation(app, Some(app), None))
end

test("session cookie round trip uses its host-scoped name") do
  # An inert parser fixture, not a credential issued by any server.
  let token = Crypto.sha256_hex(Bytes.from_utf8("Bind cookie parser fixture"))
  let cookie = "__Host-bind_session=#{token}"
  assert(read_session_cookie(Some("other=1; #{cookie}; another=2")) == Some(token))
  assert(read_session_cookie(Some("other=1")) == None)
  assert(read_session_cookie(None) == None)
  assert_eq(clear_session_cookie(),
    "__Host-bind_session=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax")
end

test("a session mutation requires the browser transport and its CSRF tag") do
  let app = "https://app.bind.test"
  # No persisted session, actual account, or real credential.
  let fixture_tag = Crypto.sha256_hex(Bytes.from_utf8("Bind CSRF decision fixture"))
  let session = AuthenticatedSession {
    user_id: "fixture-user",
    authenticated_at: 100,
    csrf_token: fixture_tag
  }
  let json_type = Some("application/json")
  assert(allow_session_mutation(session, app, Some(app), json_type, Some(fixture_tag)))
  assert(!allow_session_mutation(session, app, Some(app), json_type, None))
  # A stale form from an earlier synthetic session has a different inert tag.
  let previous_form_tag = Crypto.sha256_hex(Bytes.from_utf8("Bind prior form fixture"))
  assert(!allow_session_mutation(session, app, Some(app), json_type, Some(previous_form_tag)))
end
