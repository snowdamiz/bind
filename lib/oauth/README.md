# GitHub OAuth sign-in

Apply the `20261126201745_github_oauth` Postgres migration after the accounts migration. Set the public OAuth App client ID in `BIND_GITHUB_OAUTH_CLIENT_ID` and supply its secret as the systemd credential `github_oauth_client_secret`. Register `<api origin>/v1/auth/github/callback` on the OAuth App used for sign-in.

The API database role needs access to `github_oauth_states`, `identities`, `users`, and the session tables.

Call `GithubProvider.github_oauth_from_environment(app_origin, api_origin)` with the configured HTTPS origins. Pass the config and Postgres pool to `GithubOauth.register_github_oauth_routes` along with two callbacks.

- Check the sign-in limit using the trusted ingress client address. The callback returns `Ok(true)` to admit, `Ok(false)` to reject, or `Err` if the check failed.
- Resolve the `VerifiedGithubIdentity` with `GithubIdentity.resolve_github_user` and issue the session on the same transaction. The callback receives the request's optional Cookie header for session rotation and returns the session's `Set-Cookie` value after commit.

Each start replaces the browser's pre-login cookie. The callback consumes the matching state before exchanging the code. Periodically call `GithubOauth.prune_github_oauth_states` to remove expired rows from abandoned flows. Identity writers that can claim a verified address must share the resolver's transaction lock on the case-insensitive email.

## Browser check

Run from the repository root with the pinned `meshc`, PostgreSQL's `initdb`, `pg_ctl` and `psql`, OpenSSL, and the Chromium installation used by the web app's Playwright tests.

```sh
node lib/oauth/tests/browser/verify.mjs
```

Set `MESHC` or `PG_BINDIR` to select local tools. The fixture builds the Mesh handlers, creates a disposable loopback Postgres cluster, starts a mock provider, and navigates Chromium over HTTPS. The success path reaches the web origin with the requested path and a session for the intended user.
