# Record resolution

`Resolve.plan_route` takes a decoded `RawRecord`, a project bundle, the load
unit's pinned snapshot version, and the project's parser context. It returns a
route plan or a typed error. The registry's globally unique `project_id` is the
tenant boundary. Edge captures also require the record's service, template, and
exact published parser version to match. The caller supplies rules for each edge
version and the current privacy transforms for those fields.

Edge version numbers must be positive, fit UInt32 and meet the bundle's
minimum, independently of their membership in the service's issued versions.
The gateway must have finalized all inner-edge tags before the record reaches
this resolver: an inner tag in a field name, string, array, or nested object
(including an overwritten nested member) rejects the edge record, even if
the field would otherwise be dropped or masked. The check uses the parser's
existing inner-tag recognizers. It does not replace the wire-type check,
the initial typed parse, or the parse with the current privacy transforms.
Absent fields stay absent, explicit nulls are `Missing`, and finalized
tokens keep the parser's existing `FieldResult` semantics. An invalid edge
capture never falls back to another route.

## Loader callback

The projection callback to `LoadPlan.plan_unit` receives the pinned snapshot
version, the record's ordinal and index, and the segment-validated `RawRecord`.
Read the latest registry bundle for the record's project at or below the pinned
version. Set `RouteBundle.as_of_snapshot` to the pinned global version that the
read used. Pass the bundle, pinned snapshot, record, and project parser context
to `plan_route`. A `WrongBundle` error identifies a scope or snapshot mismatch.
`InvalidEdge` and `InvalidSdkCapture` identify rejected captures.

`RegisterSdkTemplate` carries the literal hash and literal parts for the
immediate SDK registration. Use both values to distinguish a hash collision.
`registry_templates` stores the source kind as `sdk_template` and the match
pattern as `args` with the plan's literal parts.
`MineUnknown` directs the caller to the miner. Registry reads, registration,
mining, and writes belong to the loader and registry. Use `count_route` with
one `records_by_route` map per project.

The integrated consumer contract is intentionally unchanged. In the historical
integrated tree (d5bf80ad), `ProjectMatcher.pin` preserves the original
publication key separately from the load unit's global snapshot pin.
`PublishedMatcher.compile_bundle` owns the numeric template/event storage
identities and rejects competing identical SDK literal routes and duplicate
object signatures; hash buckets can still hold distinct literal arrays.
`PublishedMatcher.select_parser` and `HostedLoad` own release-version
authority: a known release uses its pinned version, an unknown release
may select the newest active parser, and an unresolved release is an error.
A route hit is not a parser version selection. Published hosted projection
still requires separately pinned admission/issue authority for edge,
call-site and protected-field routes; the normal hosted bundle compiler
does not populate the service edge and call-site indexes. This package's
fixture exercises routing, not end-to-end edge admission or log persistence.

## Lookup keys

- `sdk_literal_hash` is the section 4 skeleton hash. It uses FNV-1a 64 over the
  UTF-8 compact JSON array of literal parts and returns 16 lowercase hex digits.
  Empty parts and literal boundaries contribute to the hash.
- `object_shape_signature` is SHA-256 over a compact JSON array of key paths.
  Each path is an array of key components. Object keys sort lexically and a
  parent path precedes its descendants. Arrays are leaves. For a repeated key,
  the last value determines its descendants.
- `index_paths` takes the unique path suffixes and Swift module aliases for one
  service and commit. A known release selects its mapped commit. An unknown
  release can select the default commit. A reported span limits matching to
  its candidates, with the reported column applied on the start line. If the
  path resolves and the span supplies no candidates, the reported function can
  supply candidates from that file. A candidate group whose skeletons miss
  goes to the miner.

## Additive integration follow-ups (not part of this recovery)

- **Independent site identity and unmatched propagation.** Resolve source
  location independently of the winning template so a unique site (including
  an opaque site with no candidates) can survive SDK/edge precedence,
  SDK registration and miner handoffs. Shared skeletons must not disambiguate
  distinct sites; absent/ambiguous location stays unknown. Introduce an
  additive result or metadata API and wire it through the pinned index and
  loader before changing any consumer. Keep the release-to-commit authority,
  span/column/symbol and suffix rules, and restricted-miss semantics. Site
  identity must not be guessed from a template storage ID.
- **Object-message routing.** Compile the optional section 5 message pattern
  at its declared path, require a string at that path, and return capture
  provenance (path and original byte offsets). Validate that the declared
  path exists in the shape and is not a containing object. Define ambiguity
  and shape-only fallback at bundle compilation together with the existing
  duplicate-route checks; do not silently choose one competing exact route.
  Retain the canonical SHA object key rather than replacing it with raw
  encoded paths.
- **Parser compatibility.** Check the selected published parser's actual input
  kind: text requires a string body, object an object, args the exact ordered
  literal parts and valid arity. An SDK alias does not synthesize a body,
  nor does a body synthesize args. This must compose with the loader's
  pinned release authority, immutable publication and privacy projection,
  with explicit behavior for a matched template but unavailable parser.
  Do not silently switch a known release to a different parser version.
  Qualify with actual `Parser.run_record` results, not just route hits.
- **Precompiled call-site tries.** Compile restricted tries and object
  indexes once per immutable service/commit candidate group at bundle
  publication/acquisition rather than rebuilding on each record. Preserve
  longest whole-component suffix, default commit only for unknown release,
  containing spans, start-line column restriction, symbol fallback and the
  matcher's tie-break, captures and error propagation. Measure the real
  matching throughput before changing this representation.

## Regression tests and laws

From the repository root with the recorded Mesh toolchain:

```sh
meshc test lib/registry/resolution/tests/route_keys.test.mpl
meshc test lib/registry/resolution/tests/resolution.test.mpl
(cd lib/registry/resolution && meshc verify . --json)
```

The tests exercise the actual SDK arity and edge version predicates,
32-bit version and signed 64-bit numeric bounds, wire and privacy checks,
finalized tokens and null/missing fields, FNV-1a/SHA-256 golden keys,
Unicode and literal boundaries, reordered/duplicate/flat versus nested
keys, and 4,000-member objects. The two scalar result laws are in the active
`laws/` root; concrete non-scalar law candidates and remaining obligations
are in [laws-pending/](laws-pending/README.md), tracked under
[M17 issue #41](https://github.com/snowdamiz/bind/issues/41).

Local native execution passed with the D19 candidate toolchain at
`768c8edf54514d732982a986853ab7a8d55eeb86`: both resolver suites, both
active laws and their independent proof replays passed. The four executable
pending laws have target-specific unsupported verdicts. See the
[qualification receipt](../../../docs/gates/resolver-routes.md) for the
exact tested tree, fixture output and remaining integration checks.

## Compiled fixture

```sh
mkdir -p .build
meshc build lib/registry/resolution/fixtures --output .build/bind-resolution-fixture
.build/bind-resolution-fixture
```

The executable decodes segment-format records and checks their plans. Its
bundle is fixture data. It prints one selected record for each route in
`records_by_route`.
