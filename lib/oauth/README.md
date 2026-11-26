# GitHub OAuth sign-in

## Enable GitHub sign-in

Provision the `bind_api` role before applying the Postgres migrations. The `github_oauth` migration creates the OAuth tables. The `github_oauth_api_grants` migration adds the OAuth write grants to the role. Keep the existing auth grants for reading `users` and `identities` and writing sessions and sign-in attempts.

Set `BIND_GITHUB_OAUTH_CLIENT_ID` to the sign-in OAuth App's client ID in the API environment. The API mounts these routes when the client ID is set and database-backed auth is enabled. Health-only and email-only setups can omit the client ID.

Use the API's `BIND_APP_ORIGIN` for the app. The callback origin defaults to HTTPS on `BIND_API_HOST`. To override it, set `BIND_API_ORIGIN` to a bare HTTPS origin. Register `<api origin>/v1/auth/github/callback` on the OAuth App.

Supply the client secret as the systemd credential `github_oauth_client_secret`. For a local setup, set `BIND_GITHUB_OAUTH_CLIENT_SECRET_FILE` to the path of a readable secret file.

Set `BIND_AUTH_CLIENT_IP_HEADER` to the ingress header that carries the client IP. Use this setting only when trusted ingress replaces the header and controls access to the API listener. Email and GitHub confirmations share the limit of 10 attempts per client address in 10 minutes. With the header unset, both use the existing shared loopback bucket.

## Browser contract

Use `credentials: "include"` for both POSTs. The API handles preflights and includes credentialed CORS headers for the configured app origin. Both POSTs return `Cache-Control: no-store`.

1. POST `{"return_to": "/org/project/logs"}` to `/v1/auth/github/start` as JSON. Use the `authorization_url` from the 200 response to navigate to GitHub. Each start replaces the browser's pre-login cookie and creates state valid for 10 minutes. Unsafe return paths fall back to `/`.
2. GitHub calls `GET /v1/auth/github/callback`. A valid code and state redirect to the configured app's `/login/github/confirm#code=…&state=…`. A provider error or malformed callback returns 400. The handler leaves state untouched and sends `Cache-Control: no-store` and `Referrer-Policy: no-referrer`.
3. Read `code` and `state` on the confirmation page and remove the fragment from the browser's URL with `history.replaceState`. POST both values as JSON to `/v1/auth/github/confirm`. The handler consumes the matching unexpired state before exchanging the code. It commits the verified identity and the new or rotated session together, then sends `Set-Cookie`. Navigate to the `return_to` value from the 200 response.

Periodically call `GithubOauth.prune_github_oauth_states` to remove expired rows from abandoned flows. Identity writers that can claim a verified address must share the resolver's transaction lock on the case-insensitive email.

## Browser check

Run from the repository root with the pinned `meshc`, PostgreSQL's `initdb`, `pg_ctl` and `psql`, OpenSSL, and the Chromium installation used by the web app's Playwright tests.

```sh
node lib/oauth/tests/browser/verify.mjs
python3 services/api/tests/verify_auth.py --browser
```

Set `MESHC` or `PG_BINDIR` to select local tools. The library fixture exercises the OAuth handlers on their own. The API fixture applies the real migrations, uses the assembled routes against a mock GitHub provider, and checks session rotation, rollback, replay, and the shared rate limit. With `--browser`, it also verifies cross-origin sign-in in Chromium over HTTPS.
