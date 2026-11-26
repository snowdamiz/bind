# Loader registry snapshots

`RegistrySnapshot.current_version(pool)` reads the single global clock row.
The clock starts at 1 and advances with each committed publication, including
publications for other projects. A publisher rollback leaves the committed
clock and bundles unchanged.

`RegistrySnapshot.read_at(pool, project_id, as_of_snapshot, cached)` resolves
the newest immutable project bundle at or below a committed global version.
Use a pool connected as `bind_loader` and the project authenticated at ingest
and validated against the segment batch. The read sets `bind.project_id`
locally in a PostgreSQL transaction. The SQL function requires that scope and
reads under RLS. It checks the global pin and looks up the project bundle
version before selecting the payload.

- `Published(key, body)` carries the stored JSON object, including any empty
  or retired contents and all live parser versions in that publication.
- `Unchanged(key)` means the supplied `BundleKey` identifies the exact
  selected project bundle. PostgreSQL skips the payload read. Pass a key only
  while its body or compiled bundle is cached.
- `Empty` means the project has no publication at or before that pin.
- An unavailable global version returns an error. Retain the latest project
  publication at or below each retained load-unit pin, even if another
  project advanced the global clock to that version.

## Load-unit contract

1. Poll `current_version` as the shard watches for publishes. If the clock
   is unchanged, keep the project bundles already resolved at that version.
   When the clock advances, compare each project's bundle key through
   `read_at` and compile only newly fetched contents. Mark a project ready
   for that version after the read and any compilation succeed.
2. For a new registry-backed load unit, persist one observed **global**
   version with the claim, then use the persisted version for every project
   in the unit. A bundle key's version identifies a project publication.
   Set `RouteBundle.as_of_snapshot` to `ProjectSnapshot.as_of_snapshot`,
   including when the actor reuses compiled contents from an earlier
   publication or builds an empty bundle.
3. On replay, read at the unit's saved global version. Keep the bundle
   selected for that pin for the unit's lifetime. A refresh may swap in a
   newer bundle for future units, while an active or replayed unit keeps
   its selected bundle. Resolve a cache miss at the saved pin.

This API applies to pins from `registry_snapshot_clock`. Existing raw-only
units use `loader_raw_snapshots` and replay through that path. Project deletion
is handled by the loader's deletion authority.

## Native PostgreSQL proof

Run the fixture from the repository root with the pinned Mesh compiler.

```sh
PG_BINDIR="$(pg_config --bindir)" MESHC_BIN=/path/to/meshc \
  python3 -B lib/registry/snapshot/tests/verify.py
```

The fixture uses two projects and a persisted load-unit pin. It checks
uncommitted and rolled-back publications, scoped reuse, multiple live versions,
retirement, historical replay, and scope cleanup after connection reuse.
The SQL probe removes payload access inside a transaction to show that only a
cache miss with a published version tries to read the bundle column.
