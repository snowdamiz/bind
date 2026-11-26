# Hosted event projection

Call `EventProjection.bind_projection_bundle(project_id, as_of_snapshot, body)
-> ProjectionBundle!String` with the project and global load-unit pin used
for `RegistrySnapshot.read_at`, and the body returned by `Published`.
`as_of_snapshot` is the global read pin, which can be later than the
publication's `BundleKey.version`. The binder compiles the exact stored spec
sources and checks their Storage v1 entries at the same array indices. A
legacy specs-only bundle requires a separate integration decision.

After routing selects an exact hosted parser, call
`project_hosted_defaults(bundle, pinned_snapshot, template_storage_id, version,
record, context) -> HostedProjection!String`. The template ID is the positive
PostgreSQL storage ID and the version is the selected published parser version.
The caller supplies the route, the stage-2-scrubbed record and a parser
context that stays fixed for replay of the unit.

| Result | Load-unit callback |
| --- | --- |
| `HostedMatch(projection)` | Return the enclosed `LoadPlan.Projected(log, Some(event))`. |
| `HostedMiss` | Continue hosted routing. The raw log path is available when routing has established a safe raw-only outcome. |
| `RequiresStage3` | Send the record to a stage-3-aware path or fail preparation. Treat this outcome as a protected route even if the record might miss the pattern. |
| `Err(reason)` | Fail preparation. Edge captures require their own version, policy and log rendering path. |

Call this component only for projects whose field policy uses the defaults.
Storage v1 `fields[].pii` supplies the effective class. A non-`none` class,
including `pseudonymous_id`, requires a separate stage-3-aware path.
The parser compiles the immutable spec as published and uses its original
explicit transforms, including the historical class as the default label
of an explicit `hash`. Supply the authorized project's two hash keys in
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
against disposable ClickHouse 26.3.72.6.

```sh
native/mesh-codec/build-native.sh
MESHC_BIN=/path/to/meshc python3 -B lib/loadrun/tests/verify_projection.py
```

The fixture compiles the real parser at optimization level 0, projects a
segment against Storage v1 fixture data, and passes the planned rows to the
existing writer formatter. It applies the repository's canonical DDL and
checks the typed SELECT against the expectations embedded in the spec. The
elapsed times cover compilation, local projection controls and disposable
ClickHouse startup and SQL. Production parser qualification still depends on
the compiler and replay gates documented in the [parser README](../parser/README.md).
