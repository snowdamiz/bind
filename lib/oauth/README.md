# GitHub OAuth sign-in

Apply the `20261126201745_github_oauth` Postgres migration after the accounts migration. Set the sign-in OAuth App's client ID in `BIND_GITHUB_OAUTH_CLIENT_ID` and supply its secret as the systemd credential `github_oauth_client_secret`. Register `<api origin>/v1/auth/github/callback` on that OAuth App.

The API database role needs access to `github_oauth_states`, `identities`, `users`, and the session tables.

Call `GithubProvider.github_oauth_from_environment(app_origin, api_origin)` with the configured HTTPS origins. Mount the routes on the public router with `GithubOauth.register_github_oauth_routes(router, pool, config, allow_confirmation, issue_session)`.

- In `allow_confirmation(request)`, charge the sign-in limit using the trusted ingress client address. Return `Ok(true)` to admit, `Ok(false)` to reject, or `Err` if the check failed.
- In `issue_session(identity, cookie)`, resolve the `VerifiedGithubIdentity` with `GithubIdentity.resolve_github_user` and issue the session in the same transaction. The callback receives the request's optional `Cookie` header for session rotation. Return the session's `Set-Cookie` value after commit.

Configure the API edge for credentialed CORS and JSON POST preflights from the app origin. Use `credentials: "include"` for both POSTs.

1. POST `{"return_to": "/org/project/logs"}` to `/v1/auth/github/start` as JSON. Use the `authorization_url` from the 200 response to navigate to GitHub. Each start replaces the browser's pre-login cookie and creates state valid for 10 minutes. Unsafe return paths fall back to `/`.
2. GitHub calls `GET /v1/auth/github/callback`. The handler validates the code and state formats and redirects to the configured app's `/login/github/confirm#code=…&state=…`. It sends `Cache-Control: no-store` and `Referrer-Policy: no-referrer`. The redirect leaves state untouched.
3. Read `code` and `state` on the confirmation page and remove the fragment from the browser's URL with `history.replaceState`. POST both values as JSON to `/v1/auth/github/confirm`. The handler consumes the matching unexpired state, verifies the GitHub identity, and issues the session cookie. Navigate to the `return_to` value from the 200 response.

Periodically call `GithubOauth.prune_github_oauth_states` to remove expired rows from abandoned flows. Identity writers that can claim a verified address must share the resolver's transaction lock on the case-insensitive email.

## Browser check

Run from the repository root with the pinned `meshc`, PostgreSQL's `initdb`, `pg_ctl` and `psql`, OpenSSL, and the Chromium installation used by the web app's Playwright tests.

```sh
node lib/oauth/tests/browser/verify.mjs
```

Set `MESHC` or `PG_BINDIR` to select local tools. The fixture builds the Mesh handlers, creates a disposable loopback Postgres cluster, starts a mock provider, and navigates Chromium over HTTPS. It checks that callback GETs leave PostgreSQL and the provider untouched, that both POSTs enforce the origin and JSON content type, and that the browser reaches the stored return path with a session for the intended user.
