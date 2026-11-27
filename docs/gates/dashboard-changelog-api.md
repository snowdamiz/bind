# Dashboard changelog API

The T6.8 changelog uses the registered `GET /v1/projects/:project_id/dashboard/changelog` route. It authenticates the browser session, checks project visibility and the deletion journal, and derives `can_revert` from the same Postgres permission function as the revert POST.

The route returns up to 50 entries in descending revision order. A positive, canonical int64 `before` is exclusive. The response sets `next_before` to the last returned revision when an older entry exists and to `null` otherwise. It reports the current head even on older pages. Revision IDs stay decimal strings, and timestamps use UTC with six fractional digits. Existing clients can still read `base_revision` and `trigger`.

Summary text comes from the trusted publisher and is capped at 512 characters. Each change exposes the operation, reason, and item or page references. The route omits unsupported fields and invalid optional values. An unusable operation appears as `null`, which the page renders as unavailable change details. The dashboard reader's 1 MiB response cap also applies to history.

## Local verification

Use `MESHC` to select the compiler built from the [Bind Mesh pin](../mesh-pin.md). Use `PG_BINDIR` to select a local PostgreSQL installation. Run from the repository root.

```sh
PYTHONDONTWRITEBYTECODE=1 python3 services/api/dashboard/tests/verify_reads.py
PYTHONDONTWRITEBYTECODE=1 python3 services/api/dashboard/history/verify.py
```

For the browser check, install the locked web dependencies and the Playwright Chromium build.

```sh
(cd web && npm ci && npm exec -- playwright install chromium)
PYTHONDONTWRITEBYTECODE=1 python3 services/api/dashboard/history/verify.py --browser
```

On 2026-11-27, both HTTP fixtures and the browser check passed on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and disposable PostgreSQL 17.11. Web typechecking and 186 unit tests passed.

- Two authenticated tenants each read their own history and receive 404 for the other tenant's project. The fixtures also cover restricted projects, invalid sessions and origins, empty history, viewer permissions, pending deletion, and project tombstones.
- The history fixture checks 50-entry pages, the exact boundary, invalid cursor values, IDs above JavaScript's safe integer range, and microseconds preserved from a non-UTC database session. A stored change contains private data larger than the response cap. The response contains only its public fields. The fixture seeds one predecessor directly above the safe-integer limit, then uses the real Postgres publisher for the rest of the chain.
- The HTTP fixture publishes a revert through the existing POST. Chromium loads the production web build over local HTTPS, follows the older-page link, and submits the real revert by keyboard. Both runs confirm the new head, original entry, revert link, restored page title, and audit record in PostgreSQL.

The fixture covers the assembled local API and Chromium. Production deployment and browser coverage beyond Chromium remain unverified. The pinned Mesh HTTP parser drops bare query keys and collapses duplicate keys before the route can inspect them. Validation applies to the `before` value exposed by `Request.query`.
