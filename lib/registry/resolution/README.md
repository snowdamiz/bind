# Record resolution

`Resolve.plan_route` takes a decoded `RawRecord`, a project bundle, the load
unit's pinned snapshot version, and the project's parser context. It returns a
route plan or a typed error. The registry's globally unique `project_id` is the
tenant boundary. Edge captures also require the record's service, template, and
exact published parser version to match. The caller supplies rules for each edge
version and the current privacy transforms for those fields.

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

## Compiled fixture

```sh
mkdir -p .build
meshc build lib/registry/resolution/fixtures --output .build/bind-resolution-fixture
.build/bind-resolution-fixture
```

The executable decodes segment-format records and checks their plans. Its
bundle is fixture data. It prints one selected record for each route in
`records_by_route`.
