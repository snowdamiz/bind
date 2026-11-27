# T3.1.5 GitHub redelivery gate

`GithubRedelivery.run_redelivery_page` lists failed deliveries with a GitHub App JWT. It matches each provider GUID against `github_deliveries` and uses the numeric provider ID for the redelivery POST. The transport accepts the GitHub API origin and an IPv4 loopback origin for tests. Each request disables redirects.

The reader lists deliveries without a status filter and classifies the
results locally. GitHub documents its failure filter as selecting HTTP
400–599. Listing all statuses also exposes deliveries with no HTTP
response. A known 2xx attempt for the same GUID on the page suppresses
redelivery. Each reservation still checks the durable signed inbox across
pages and worker attempts. [GitHub delivery API](https://docs.github.com/en/rest/apps/webhooks?apiVersion=2026-03-10#list-deliveries-for-an-app-webhook)

The worker commits a PostgreSQL reservation before sending a POST. Each GUID has at most three reservations. A reservation holds the GUID for 15 minutes and counts toward the cap if the worker stops or loses the response. The signed inbox still handles a delivery that arrives while a redelivery request is in flight.

The 15-minute scheduler starts with an empty cursor and reads subsequent pages using `next_cursor`. A provider pause returns the current cursor, HTTP status, and raw rate-limit headers, with empty strings for absent headers. A 413 returns the event and optional repository ID for the scheduler's fallback. The database remembers that decision when an older failure for the same GUID appears.

## Reproduce the gate

Use Python 3, a C compiler, OpenSSL, PostgreSQL, the [pinned Mesh compiler and runtime](../mesh-pin.md), and the Rust toolchain and cached dependencies required by [`mesh-rs256`](../../native/mesh-rs256/README.md). Set `PG_BINDIR`, `MESHC`, and `MESH_RT_LIB_PATH` when those tools are outside the default paths. Set `BIND_MESH_SOURCE` if the pinned Mesh source lives in another checkout.

```sh
python3 lib/github_app/redelivery/tests/verify.py
```

The gate passed on Apple Silicon with pinned Mesh and PostgreSQL 17.11.
It recovered both a push rejected by the native inbox with HTTP 503 and
a push whose provider record had no HTTP status. Each signed redelivery
produced one inbox entry, one `repo.sync` job, and one Jobs receipt.
Replaying an admitted GUID caused no further provider POST or Jobs entry.
A failed record with a 2xx attempt on the same page produced no reservation.

Eight worker processes competed for the first and final reservations. After an ambiguous disconnect and a provider error, the run stopped at three POSTs for the GUID, even when the provider returned a different numeric ID. The gate also covered pagination, the 413 decision, provider pauses, App JWT verification, redirects, database grants, and migration replay. The provider, the native inbox, and PostgreSQL all listened on loopback.
