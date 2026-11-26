# Per-project registry matcher actors

Create one `ProjectMatcher.start_registry()` per shard process. Start a worker
for each authenticated project with the loader pool and a `CompileBundle`
function. Each worker polls the global clock at one-second intervals after its
previous attempt completes. The registry's view service handles reads and swaps.
SQL and compilation run in the project workers, so readers can acquire a ready
bundle during a refresh. Stop the project workers from their owner before closing
the pool.

`read_status` reports the last ready matcher and any refresh failure. A failure
leaves the ready matcher available. For a registry-backed load unit, persist the
global pin with the claim, call `pin` for each project at that exact pin, and keep
the returned matcher for the unit's lifetime. A replay can load a historical
bundle at the saved pin, including after a restart. It leaves the current view
alone. `PinnedMatcher.key` identifies the selected project publication when one
exists. `routes.as_of_snapshot` is the global pin used by `Resolve.plan_route`.
When only the global pin advances, the worker passes its project key to
`RegistrySnapshot.read_at` and reuses the compiled indexes if PostgreSQL reports
`Unchanged`.

The compiler receives the whole stored body and `BundleKey`. It must compile all
indexes using authority frozen for that key. A compiler may run concurrently for
a refresh and a historical acquisition. It returns routes tagged with the
publication's project and version. Acquisition sets the unit's global pin.

The original publisher stores byte-exact parser spec strings in `specs`. These
provide parser definitions and match patterns. Building usable SDK, object and
prefix routes also requires authoritative numeric template IDs. The live test
supplies those IDs separately, keyed by `BundleKey`. A production compiler for
the planned `storage` version 1 can read numeric IDs and publication-time field
metadata from that envelope. The published `fields[].pii` is the registry
classification at the selected key and can differ from the parser declaration.
Historical specs-only bundles require their own immutable authority. Edge
admission, parser retirement floors and call-site resolution also require
separately pinned authority.

## Local verification

With PostgreSQL 17, Docker and the pinned Mesh compiler, run from the repository
root.

```sh
PG_BINDIR="$(pg_config --bindir)" MESHC_BIN=/path/to/meshc \
  python3 -B lib/registry/matcher_actor/tests/verify.py
```

The fixture publishes through the existing Mesh publisher using disposable
PostgreSQL and ClickHouse. It inspects the persisted PostgreSQL bundle, records a
real loader-unit global pin, and uses the actual spec strings for SDK, object and
prefix routing. It pauses compilation of the next bundle until all four reader
actors have routed records during the pause, then requires all four to see the
new match within 10 seconds of invoking the publisher. It also revokes payload
access during an unrelated publish, induces a compiler failure after reading a
new project publication, and replays the saved unit pin after restarting the
project worker.

On PostgreSQL 17.11 with Mesh pinned at `61f423a8a`, two runs observed the new
match in 1.018 and 1.028 seconds. The four readers routed all 5,088 and 5,560
fixture records, respectively. PostgreSQL returned a bundle with `specs` as the
sole top-level member and preserved the original bytes of every spec string.
The existing snapshot reader proof and resolver fixture also passed.
