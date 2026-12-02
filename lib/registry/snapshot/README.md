# Loader registry snapshots

`RegistrySnapshot.current_version(pool)` reads the single global clock row.
The clock starts at 1 and advances with each committed publication, including
publications for other projects. A publisher rollback leaves the committed
clock and bundles unchanged. The base registry serializes allocation through
the clock row in the publication transaction. This assumes a consistent
authoritative registry; an observation from a lagging or restored database
must never authorize a regressed loader pin.

`RegistrySnapshot.read_at(pool, project_id, as_of_snapshot, cached)` resolves
the newest immutable project bundle at or below a committed global version.
Use a pool connected as `bind_loader` and the project authenticated at ingest
and validated against the segment batch. The read sets `bind.project_id`
locally in a PostgreSQL transaction. The SQL function requires that scope and
reads under RLS. It checks the global pin and looks up the project bundle
version before selecting the payload.

- `Published(key, body)` carries the stored JSON object, including any empty
  or retired contents. The publisher must include all live parser versions;
  the read API does not validate or reconstruct the publication.
- `Unchanged(key)` means the supplied `BundleKey` identifies the exact
  selected project bundle. PostgreSQL skips the payload read. Pass a key only
  while its body or compiled bundle is cached.
- `Empty` means the project has no publication at or before that pin.
- An unavailable global version returns an error. Retain the latest project
  publication at or below each retained load-unit pin, even if another
  project advanced the global clock to that version.

## Load-unit contract

1. Poll `current_version` as the shard watches for publishes. For a ready
   project, `needs_refresh(ready_version, observed_version)` is true only
   for a strictly newer observation. If the clock is unchanged, do not
   call `read_at` for that ready project. When the clock advances, compare
   each project's bundle key through `read_at` and compile only newly
   fetched contents. Mark a project ready for that version (including
   `Empty` and `Unchanged`) only after the read and any compilation succeed.
   A new or evicted project, failed refresh, or replay cache miss may need
   a read without a fresh clock advance. Zero denotes a cold cache, not a
   valid registry pin. A regressed or invalid observation is a failure of
   the forward polling path, not permission to keep claiming at a lower
   version; `needs_refresh` is not a claim authorization check.
2. For a new registry-backed load unit, persist one observed **global**
   version with the lease-fenced claim, then use the persisted version for
   every project in the unit. Per section 6, choose the newest version
   the loader has, without stepping back from a prior claim on that shard,
   even across restart or takeover. A new unit may skip global versions;
   its frontier must use the first unit pinned at or above each version,
   including heartbeat/empty units. A bundle key's version identifies a
   project publication, not a global readiness watermark.
   Set `RouteBundle.as_of_snapshot` to `ProjectSnapshot.as_of_snapshot`,
   including when the actor reuses compiled contents from an earlier
   publication or builds an empty bundle.
3. On replay, read at the unit's saved global version. Keep the bundle
   selected for that pin for the unit's lifetime. A refresh may swap in a
   newer bundle for future units, while an active or replayed unit keeps
   its selected bundle. Resolve a cache miss at the saved pin; reading an
   older pin must not lower the forward readiness watermark. Keep the
   pinned source, policy and prepared manifest as required by section 6,
   independent of later publication and retention.

This API applies only to pins from `registry_snapshot_clock`. The historical
raw-only path used `loader_raw_snapshots`; do not interpret those separate
identities as registry versions. The loader's deletion authority must handle
project deletion. Safe retirement requires retaining all selected bundles and
associated pins while unfinished units, repairs, generations or retained
backup chains need them (section 6); a missing selected bundle could otherwise
look like an empty project.

## Standalone verification

Run the fixture from the repository root with existing PostgreSQL binaries
and the pinned Mesh compiler. The fixture applies only the three historical
tenant prerequisite pairs, the canonical base registry, and the exact
snapshot-read pair. The earlier `registry_parser_spec_source` migration is
not required for this read API.

```sh
PG_BINDIR="$(pg_config --bindir)" MESHC_BIN=/path/to/meshc \
  python3 -B lib/registry/snapshot/tests/verify.py
```

This runs the active D20 laws and compiled Mesh tests, including the cache
decisions. To exercise just the PostgreSQL artifact without claiming Mesh
evidence:

```sh
python3 -B lib/registry/snapshot/tests/verify.py --sql-only
```

The standalone SQL fixture uses two projects and an observed historical pin. It checks
uncommitted and rolled-back publications, scoped reuse, multiple live versions,
retirement and historical reads. The Mesh fixture additionally checks scope
cleanup after connection reuse.
The SQL probe removes payload access inside a transaction to show that only a
cache miss with a published version tries to read the bundle column, not a
ready project's same publication under a new global pin.

The original fixture in `6459afa` required the historical loader metadata,
claim and pin schema to persist an actual load-unit pin. Those dependencies
are not recreated here. The standalone package does not implement the
loader poll/swap loop, lease-fenced monotonic claims, durable replay, frontier,
or the current policy/manifest/retirement protocol. Actual T2.4.4 loader
acceptance remains pending until that integration demonstrates that ready
projects perform no bundle fetch on equal global versions, unrelated
publications do not reload payloads, and replay/takeover never regress new
claims. See [gate receipt](../../../docs/gates/registry-snapshot.md).

The database-required Mesh test lives in `.integration/` so the hermetic recursive regression suite does not try to open an absent database. The dedicated fixture runs this exact file explicitly with its disposable loopback database; it cannot silently skip it.
