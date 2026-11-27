# T3.1.6 GitHub App connect provider gate

The `bind-github-app-connect` package lives in `lib/github_app/connect`. Import `verify_github_app_connect` from `GithubAppConnect`. The caller validates the pending connect state and admits the one-time code before calling the provider. The browser flow, endpoint composition, and database authority belong to the caller. [Bind §11 installation flow](../plan/11-github-app.md#installation-binds-one-github-account-to-one-organization)

```mesh
verify_github_app_connect(client_id :: String,
  client_secret_file :: String,
  code :: String,
  installation_id :: Int) -> VerifiedGithubAppConnection!GithubAppConnectError
```

The provider posts the code and the GitHub App credentials to `https://github.com/login/oauth/access_token`. It requires a `ghu_` bearer token and empty OAuth scope. It uses the same token for both REST lists at `https://api.github.com` with API version `2026-03-10`. A complete installation list must contain the requested ID before the provider reads that installation's repositories. GitHub scopes the repository list to repositories the authenticated user has explicit permission to access. [GitHub code exchange](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app) · [User installation and repository lists](https://docs.github.com/en/rest/apps/installations?apiVersion=2026-03-10#list-app-installations-accessible-to-the-user-access-token)

Success contains the installation ID and the complete repository list in provider order. Each repository has `id`, `full_name`, `default_branch`, and `private`. IDs are positive signed 64-bit integers read from exact JSON number tokens. A confirmed empty repository list is valid. Errors are typed and contain no provider body, header, or credential data. The access token stays in memory for the exchange and reads. The provider discards the refresh token and writes no credentials. The pinned HTTP client accepts the bearer header as a `String`, so the package provides no guarantee of memory zeroization.

## Completeness and limits

- Each list allows 10 pages of 100 rows. Every page must agree on `total_count`, contain exactly the expected number of rows, and have unique IDs across the list. A missing installation yields `InstallationNotAccessible` after a complete scan. A failed page yields an error and no partial result.
- The provider builds URLs from the bound origin, endpoint, and page number. The visible `Link` value must agree with the endpoint and expected page targets. A nonfinal page requires `rel="next"`. The pinned client collapses repeated HTTP header lines into a map, so the provider can validate only the visible value. GitHub's offset pagination provides no snapshot across pages. A same-count access change can escape the count and duplicate checks. [GitHub REST pagination](https://docs.github.com/en/rest/using-the-rest-api/using-pagination-in-the-rest-api?apiVersion=2026-03-10)
- The exchange body cap is 16 KiB. Each list response is capped at 1 MiB. The HTTP timeout is up to five seconds per request within a 15-second monotonic budget for the call. Redirects are disabled on all requests. The loopback entry point accepts only literal `http://127.0.0.1:<port>` origins.

## Verification result

The gate ran on Apple Silicon against Bind integration base `9017cfd9d82811c65bb2455d4f52ecf73865d8c6` with Mesh `0.1.8`. The compiler and runtime came from a clean checkout of the [Mesh pin](../mesh-pin.md) at `61f423a8a32eff8ab929df84c10411b17e5ff088`, built with Rust 1.99.0 and LLVM 21.1.8.

```sh
MESHC=/path/to/pinned/meshc python3 lib/github_app/connect/tests/verify.py
```

```text
PASS GitHub App connect provider (60 loopback cases)
```

## Assembled API

`POST /v1/projects/:project_id/github/connect` accepts an empty JSON object
from the authenticated app origin with the session CSRF token. Owners and
admins receive `201` and the GitHub App installation URL. The URL carries the
committed one-time state.

Register `/v1/github/connect/callback` at the API origin on the GitHub App
with user authorization during installation enabled. The callback requires
the original session, `state`, `code`, and `installation_id`. After verifying
the full user-visible list, it records that subset. A single verified
repository is linked and queued for sync in the same transaction. Its
redirect goes directly to the project's install screen. Other results
redirect to the project's `/onboarding/repo` with the installation ID.
Redirects carry neither code nor state. [Repository choice contract](github-repository-choice.md)
[GitHub App callback settings](https://docs.github.com/en/apps/maintaining-github-apps/modifying-a-github-app-registration#requesting-user-authorization-oauth-during-installation)

Set `BIND_GITHUB_APP_SLUG` and `BIND_GITHUB_APP_CLIENT_ID` for the read-only
GitHub App. Deliver its separate `github_app_client_secret` credential under
`$CREDENTIALS_DIRECTORY`. Apply the installation authority, pending
connect, and repository choice migrations and provision the Mesh Jobs
producer before enabling the routes. The callback from a
GitHub-initiated install without pending Bind state still needs project
selection.

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql@17/bin python3 -B services/api/tests/verify_github_connect.py
```

The assembled Mesh listener, PostgreSQL 17.11, and loopback GitHub provider
passed. The gate covered owner and viewer access, CSRF, wrong session,
exact wide IDs, percent-encoded OAuth code, refused installation access,
and replay with zero additional provider calls. The picker returned the
provider's exact metadata and retried selection without duplicating links,
audit entries, or Jobs. An injected deferred singleton enqueue failure
rolled back the verified subset, link and audit. Denying the callback's final
redirect lookup also rolled back the subset. The fixture changed only the
provider origins in its disposable API build. Live callback delivery from
GitHub and production sync consumers remain open.

The gate used separate loopback OAuth and REST origins and a third listener to detect redirect or Link traversal. It checked the form, REST headers, reuse of the same user token, membership before repository access, bigint neighbors beyond `2^53`, and the signed bigint maximum. It exercised 1,000 repositories and rejected malformed JSON, ambiguous fields and page links, count changes, duplicate IDs, truncation, byte and page overflow, redirects, and a deadline across individually timely requests. The gate closed its listeners and removed its temporary credential and executable. All OAuth traffic was synthetic.

## Production web bundle

With the web dependencies and Chromium and WebKit installed, append
`--browser` to the assembled API command. Both browsers loaded the
production Vite bundle over loopback TLS with a fixture session and the
normal Mesh API. Only the GitHub installation navigation and provider
responses were synthetic.

Both browsers started the connection, followed the native callback, and
selected one of two adjacent repository IDs above `2^53` using the
keyboard. Reload restored the linked status. PostgreSQL held exactly the
selected repository link and one matching `repo.sync` job per project,
with the exact numeric IDs and verified branch ref. Test processes and
temporary outputs were removed.
