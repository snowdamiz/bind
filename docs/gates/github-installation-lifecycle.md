# T3.1 GitHub installation lifecycle dispatch

`dispatch_installation_lifecycle` takes the claim context from the trusted `bind-github` Jobs consumer. The consumer establishes namespace and signed webhook provenance. The context carries `github.lifecycle`, version 1, the `github` queue, and the exact `installation` action and numeric installation ID. The consumer supplies the configured numeric GitHub App ID and a callback for its per-attempt app JWT. The webhook secret and app credentials must belong to the same app. [Webhook gate](github-webhook.md) · [Dispatch package](../../services/worker/github_lifecycle/github_lifecycle.mpl)

The dispatcher uses one JWT for HTTPS GETs to `api.github.com`. Each read asks for revalidation, has a five-second timeout and a byte limit, and disables redirects. The exact installation and app identity responses are capped at 64 KiB each. The app installation list is capped at 512 KiB. The `bind_worker` transaction serializes read and write attempts for the same installation. A concurrent attempt returns a hold before reading GitHub.

## Authority and held cases

- An exact 200 must carry the requested installation ID, the configured app ID, and an explicit suspension field. A valid suspension timestamp pauses authority and preserves data. An available installation stays active if claimed, otherwise it stays or becomes unclaimed. Current GitHub state governs suspend and resume even when deliveries arrive out of order. A signed delete for an installation that still exists is held. [Exact installation endpoint](https://docs.github.com/en/rest/apps/apps#get-an-installation-for-the-authenticated-app) · [Bind installation authority](github-installation-authority.md)
- Terminal uninstall requires an authenticated `installation.deleted` observation, an exact 404, a matching app identity from `GET /app`, and absence from a complete current app enumeration. GitHub describes the 404 as resource not found and documents `installations_count` on `GET /app`. This slice accepts a count below 100 and a single unfiltered first page with no `Link` header. The page length must match the count. Every row must have valid authority fields for the same app, and installation IDs must be unique. A missing count, pagination, or a bounded read failure holds the observation. This deliberately avoids drawing conclusions across changing page-number results. [Installation webhook](https://docs.github.com/en/webhooks/webhook-events-and-payloads#installation) · [Authenticated app](https://docs.github.com/en/rest/apps/apps#get-the-authenticated-app) · [App enumeration](https://docs.github.com/en/rest/apps/apps#list-installations-for-the-authenticated-app) · [Pagination](https://docs.github.com/en/rest/using-the-rest-api/using-pagination-in-the-rest-api)
- Ambiguous 404s, mismatched scope, missing app JWTs, malformed or partial responses, outages, and rate limits hold without changing installation or repository authority. The dispatch uses app authentication throughout. Terminal proof enters `GithubUninstall` on the same transaction, which records revocation and the scoped database purge. Revoked IDs stay revoked on later active or suspended reads. Checkout targets remain pending for the owned-storage integration. [Uninstall store and cache ownership](github-installation-uninstall.md)

## Production integration still pending

The trusted lifecycle Jobs consumer, same-app credential binding, and retry handling for holds still need wiring. The webhook uses a separate coalescing key for signed deletes. This preserves the terminal action alongside waiting nonterminal work. Deliveries acknowledged under the old key can still lack a terminal job. Confirm live `installations_count` availability before enabling terminal processing. Repository changes, resume reconciliation, stale-work cancellation, provider budget scheduling, and owned checkout cleanup have separate callers. [Webhook gate](github-webhook.md) · [Bind lifecycle plan](../plan/11-github-app.md#lifecycle-events-stop-work-and-delete-code-derived-data)

## Native gate

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/pinned/libmesh_rt.a \
  BIND_MESH_SOURCE=/path/to/pinned/mesh PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/worker/github_lifecycle/tests/verify.py
```

Passed on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and PostgreSQL 17.11. The fixture uses the native HMAC webhook, actual Jobs claims and settlement, disposable roles and a loopback app API. It covers a signed enqueue rollback and redelivery, independent terminal admission alongside a waiting suspend, reordered suspension and resume, unclaimed installations, concurrent dispatch, held reads with unchanged database rows, and exact terminal purge and replay. Two tenants share the same numeric repository ID. Terminal dispatch removes only the exact installation's code data and records a pending checkout target. All credentials in the fixture are synthetic. [Native fixture](../../services/worker/github_lifecycle/tests/verify.py)

The existing webhook and uninstall store gates also passed. The uninstall
fixture runs its indexing entrypoint through `psql -f` so PostgreSQL can
resolve the relative include. [Webhook gate](github-webhook.md) · [Uninstall store gate](github-installation-uninstall.md)
