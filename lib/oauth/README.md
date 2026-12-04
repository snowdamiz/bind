# GitHub OAuth sign-in

The OAuth flow uses a separate GitHub OAuth App with the `user:email` scope.
The API links only a verified primary address. The stable GitHub subject
and verified email are resolved in a PostgreSQL transaction; the API issues
the real opaque session in that transaction, along with platform audit
entries. A returning browser's previous session is replaced.

## Routes

| Method | Path | Result |
| --- | --- | --- |
| POST | `/v1/auth/github/start` | Accepts JSON `return_to`; returns `authorization_url` and a pre-login cookie. |
| GET | `/v1/auth/github/callback` | Redirects to the configured app's `/login/github/confirm` with code and state in the fragment. Does not consume state. |
| POST | `/v1/auth/github/confirm` | Accepts JSON code and state, consumes the browser-bound state, verifies the identity, issues a session, and returns `return_to`. |

Both POSTs require the configured app origin and JSON media type. The API
serves credentialed CORS for that origin alone. Browser requests use
`credentials: "include"`; the confirmation page removes the fragment
before submitting the JSON request. The pre-login cookie is host-only,
secure, HttpOnly, and SameSite=Lax. State expires after ten minutes.
The PKCE verifier stays in the pre-login cookie and its hash binds state
to that browser. The provider access token is not persisted.

The account migrations include the identities and state tables and the
scoped `bind_api` grants in `20261204185000_github_oauth`. Identity writers
that claim a verified address must share the resolver's transaction lock
on the case-insensitive address. Expired state is ineligible for sign-in;
the package exposes `prune_github_oauth_states` for periodic cleanup.

## API runtime contract

With no OAuth client ID, the existing HTTP health-only startup is
unchanged. Configured OAuth startup uses the native Mesh TLS listener.
The runtime requires configured HTTPS app and API origins
(`BIND_APP_ORIGIN`, `BIND_API_ORIGIN`), the OAuth client ID
(`BIND_GITHUB_OAUTH_CLIENT_ID`), and the credential files
`auth_database_url`, `github_oauth_client_secret`,
`tls_certificate_pem`, and `tls_private_key_pem` in
`CREDENTIALS_DIRECTORY`. The listener uses `HTTP_BIND_ADDRESS` and
`HTTP_PORT`. The `BIND_AUTH_CLIENT_IP_HEADER` must name a header that
trusted ingress replaces and protects against direct public access.
The API does not default missing client addresses to a shared bucket.

Production configuration, OAuth registration, trusted ingress qualification,
and activation are outside this task.

## Local browser check

Use the repository's pinned Mesh compiler, PostgreSQL, OpenSSL, and
the Chromium installation for the web Playwright workflow.

```sh
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgres/bin \
  node services/api/tests/verify_github_browser.mjs
```

Set `PLAYWRIGHT_ENTRY` if Playwright is installed outside `web/node_modules`.
The fixture compiles the same API router as the service, binds every
listener to loopback, and creates a disposable database under a
non-superuser, non-bypass-RLS `bind_api` role. Chromium navigates between
the local app, native TLS API, and mock provider. The fixture tests two
ordinary sign-ins, verified email linkage, PKCE, the real session hash and
rotation, the committed audit chain, and the return path. It has no live
provider dependencies.
