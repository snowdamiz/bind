# Per-project registry matcher actors

Create one `ProjectMatcher.start_registry()` per shard process. For hosted
projection, pass the loader pool, project ID, and `PublishedMatcher.compile_bundle`
to `ProjectMatcher.start_published` with that registry. Route-only callers can
pass `PublishedMatcher.compile_routes` to `ProjectMatcher.start`.
Each worker polls the global clock one second after its previous attempt
completes. SQL and compilation run in the project workers. Readers acquire
ready bundles from the registry's view service during a refresh. Stop the
project workers from their owner before closing the pool.

`read_status` reports the last ready matcher and any refresh failure. A failure
leaves the ready matcher available. For a registry-backed load unit, persist the
global pin with the claim, call `pin` for each project at that exact pin, and keep
the returned matcher for the unit's lifetime. A replay can load a historical
bundle at the saved pin, including after a restart. It leaves the current view
alone. `PinnedMatcher.key` identifies the selected project publication when one
exists. `routes.as_of_snapshot` is the global pin used by `Resolve.plan_route`.
When only the global pin advances, the worker passes its project key to
`RegistrySnapshot.read_at` and reuses the compiled publication if PostgreSQL
reports `Unchanged`. `PinnedMatcher.published` retains the compiled publication
for projection. Its route indexes identify the publication version in
`PinnedMatcher.key`.

## Published bundle compiler

`PublishedMatcher.compile_routes(key, body)` implements the existing
`ProjectMatcher.CompileBundle` callback. It is safe to run concurrently for
refresh and historical acquisition. The returned `RouteBundle` identifies the
publication by project and version. The actor sets the unit's global pin when
it acquires the bundle.

`PublishedMatcher.compile_bundle(key, body)` also returns `templates`, keyed
by numeric template ID. Each template has its stable event type IDs and a map
of all live parser versions. Each version retains its exact `spec_source`,
compiled Mesh parser, status, `valid_from_commit`, and ordered storage fields.
The source and compiled parser preserve the parser's PII declaration. The
storage fields carry the registry's PII classification at publication, which can
differ. An event name can change between specs for the same stable event ID.
The actor makes the indexes and parser metadata available together when the
publication is ready. [Hosted projection](../../loadrun/README.md)

The compiler reads the Publisher's Storage v1 envelope. It requires one
storage entry for each spec in the same position, with matching template,
parser version, and ordered field IDs and types. It checks canonical positive
PostgreSQL bigint IDs, consistent template and event identities, and field
metadata and slot assignments across versions. Malformed publications fail
as a whole. Specs-only publications fail with
`legacy specs-only registry bundle lacks pinned storage authority`.
[Published envelope](../README.md#project-snapshot-bundle)

SDK hash buckets retain distinct literal arrays. Two template IDs claiming the
same literal array fail compilation. Dotted object paths build a nested shape
for the resolver's exact key-path signature. Two template IDs claiming one
object signature also fail compilation. Text routes use the matcher's
specificity rules and its lowest-ID tie-break for equivalent paths. The full
artifact retains each template's versions even when its text route ties with
another template. Edge and call-site indexes stay empty pending separately
pinned admission and call-site authority.
[Resolution order](../../../docs/plan/06-ingest-storage.md#resolution-order)
· [Prefix selection](../../matcher/README.md#selection-order)

`PublishedMatcher.select_parser(bundle, template_id, release)` accepts a
`KnownReleaseVersion(version)` selected from pinned release and ancestry data.
`UnknownRelease` selects the newest active parser version.
`UnresolvedRelease` returns an error for missing or ambiguous authority on a
known release. A version named by the caller must belong to the pinned
publication.
[Versioning](../../../docs/plan/05-parser-artifact.md#versioning)

## Local verification

With PostgreSQL 17, Docker and the pinned Mesh compiler, run from the repository
root.

```sh
meshc test lib/registry/matcher_actor/tests/published_matcher.test.mpl
PG_BINDIR="$(pg_config --bindir)" MESHC_BIN=/path/to/meshc \
	python3 -B lib/registry/matcher_actor/tests/verify.py
```

The live fixture uses the Mesh publisher and disposable PostgreSQL and
ClickHouse. It verifies byte-exact specs, decimal IDs wider than 53 bits, and
SDK, nested-object, and prefix routes with the loader's catalog access revoked.
It pauses the next bundle's compilation until four reader actors have routed
records during the pause. All four must see the new match within 10 seconds
of invoking the publisher.

The fixture revokes bundle payload access during an unrelated publish and
checks reuse of the ready routes. It persists one malformed publication and
checks that the actor keeps the prior ready bundle. After the worker restarts,
the saved unit pin still selects the historical routes and field classification.

The live run on PostgreSQL 17.11, ClickHouse 26.3.72.6, and Mesh
`61f423a8a` observed the new match in 0.986 seconds. The four readers routed
all 5,200 fixture records. The four compiler tests, snapshot reader, resolver
fixture, and 15 prefix matcher tests also passed.
