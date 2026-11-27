# T3.1.6 local checkout eviction

`RepoCheckout.evict_repository_checkouts(root :: String, repository_id :: String) -> CheckoutEviction!String`
evicts a single repository's local checkouts without waiting for the 24-hour
cutoff. Pass the exact persisted decimal ID, from `1` through
`9223372036854775807`, in canonical form.

The cache key is shared across tenants that link the same numeric repository ID.
Before each call, the trusted lifecycle caller must prove that no active tenant
link shares the cache. Hold the existing authority fence through the call so a
publisher cannot install a new checkout. Use the configured worker-local root.

| Result | Meaning and caller action |
| --- | --- |
| `Ok(CheckoutEvictionComplete)` | No admitted SHA directory or pending tombstone remains for this ID at this root. A missing repository directory also completes. The caller can record this root's eviction as complete. |
| `Ok(CheckoutEvictionRetry)` | A lease, another cleanup, or a change to an opened position blocked completion. Keep the durable obligation pending. Recheck authority and reschedule the same repository and root with backoff. |
| `Err(message)` | The input was invalid, an unsafe path or entry blocked completion, or filesystem work failed. Keep the obligation pending and surface the error. Correct the condition and replay under the same authority checks. |

An attempt can remove some checkouts before returning retry or error. Eviction
shares the sweep's root lock and claims each checkout exclusively before moving
it to `.expired-<sha>`. A later attempt resumes from that name after a process
interruption. This uses filesystem rename and unlink semantics. Persistence
through host power loss depends on the filesystem.

The root must be an existing, worker-owned absolute path without symlink
components. The cache uses stable directories on one local filesystem, with
no mount overlays. The routine follows no symlinks. It leaves unrelated
repositories and entries outside the checkout naming scheme alone. A symlink,
foreign directory, or other unexpected occupant at a canonical repository, SHA,
or tombstone position blocks completion. A noncanonical hex SHA name also
blocks completion because it can alias a lowercase SHA on a case-insensitive
filesystem.

## Native receipt

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/pinned/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql@17/bin python3 -B services/worker/repo_maintenance/tests/verify.py
```

Passed on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`
and PostgreSQL 17.11. The fixture builds the Mesh package and its C binding in a
disposable directory. It verifies immediate eviction, neighboring IDs above
the safe integer range of JavaScript, the maximum signed-bigint ID, malformed
IDs, live leases, sweep contention, linked paths, and replay after an
unlink failure leaves a tombstone. The age-based sweep, hourly runner, and
GitHub budget regression checks also pass. [Mesh pin](../mesh-pin.md)

This receipt covers one local root. Lifecycle dispatch, authority and
durable obligation updates, worker fan-out, and index cleanup require
integration evidence. [Bind §11 lifecycle contract](../plan/11-github-app.md#lifecycle-events-stop-work-and-delete-code-derived-data)
