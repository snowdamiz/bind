# Hosted event projection

Start the project matcher with `ProjectMatcher.start_published` and
`PublishedMatcher.compile_bundle`. Acquire each project's matcher with
`ProjectMatcher.pin` at the load unit's durable global registry pin. Hold the
result for the life of the unit, including retries. The actor validates Storage
v1 from `RegistrySnapshot.read_at` and keeps the compiled parsers alongside the
routing indexes. `bundle.key` identifies the project publication and
`bundle.routes.as_of_snapshot` identifies the global unit pin.

Pass `bundle.routes` to `Resolve.plan_route`. For a hosted template, use the
pinned publication to select the parser version from the caller's release
authority. Then call
`project_hosted_defaults(bundle, pinned_snapshot, template_storage_id, version,
record, context) -> HostedProjection!String` with the same `PinnedMatcher`.
Supply the stage-2-scrubbed record and a parser context that stays fixed for
replay of the unit.

| Result | Load-unit callback |
| --- | --- |
| `HostedMatch(projection)` | Return the enclosed `LoadPlan.Projected(log, Some(event))`. |
| `HostedMiss` | Continue hosted routing. The raw log path is available when routing has established a safe raw-only outcome. |
| `RequiresStage3` | Send the record to a stage-3-aware path or fail preparation. Treat this outcome as a protected route even if the record might miss the pattern. |
| `Err(reason)` | Fail preparation. Edge captures require their own version, policy and log rendering path. |

Call this component only for projects whose field policy uses the defaults.
Storage v1 `fields[].pii` supplies the effective class. A non-`none` class,
including `pseudonymous_id`, requires a separate stage-3-aware path.
Projection runs the compiled spec from the same publication. The spec retains
its original explicit transforms, including the historical class as the
default label of an explicit `hash`. Supply the authorized project's two hash keys in
`ParserContext.hash_keys` for a spec with that transform. Missing keys fail
preparation before serialization.
`RequiresStage3` contains no log or event payload. To admit protected routes,
the loader needs the effective project policy and keys, plus the ability to
rewrite protected captures in every persisted source representation, including
`logs.body` and `logs.args`. A parser transform or a final token in a field
result alone cannot establish that the raw source is safe to persist.

Both payloads contain the same published IDs and version. The event payload
uses the registered column names, with `edge = 0`. Missing, dropped,
redacted and failed fields are omitted so ClickHouse applies the column
default. Typed timestamps use UTC milliseconds and are omitted if outside
the DateTime64(3) range. The `extra` map uses stable field IDs. Its strings
and enums are stored as text, numeric and Boolean values as JSON scalar text,
timestamps as decimal Unix milliseconds, and JSON fields as compact JSON text.
The planner and writer provide record identity, timestamp, project, retention
and event generation when producing the final JSONEachRow stream.

## Verify

Build the native codec for the pinned Mesh toolchain, then run the fixture
with disposable PostgreSQL 17 and ClickHouse 26.3.72.6.

```sh
native/mesh-codec/build-native.sh
PG_BINDIR=/path/to/postgresql@17/bin MESHC_BIN=/path/to/meshc \
  python3 -B lib/loadrun/tests/verify_projection.py
```

The fixture builds at optimization level 0. It checks projection and replay
against Storage v1 controls, including malformed metadata and explicit hashes.
It also publishes a byte-exact SDK spec, reads it at a later global pin, and
selects its route with the live project matcher. Both cases send the planned
rows through the existing writer formatter and check typed values in the
canonical ClickHouse tables. A later publication changes the SDK field's PII
class and blocks projection. Replay at the saved pin produces identical rows.
