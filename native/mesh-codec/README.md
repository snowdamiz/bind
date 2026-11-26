# mesh-codec

`Bindings.Codec` exports Mesh ABI 1 functions backed by a Rust static archive.
It uses vendored zstd and libz-rs with its C allocator for gzip.

| Function | Contract |
| --- | --- |
| `zstd_encode(input :: Bytes) -> Bytes!String` | Writes one zstd frame at level 3. Input can be empty or up to 16 MiB. |
| `zstd_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String` | Decodes a zstd stream, including concatenated frames. The inclusive output limit is 0 through 16 MiB. Each frame must fit a 16 MiB decoder window. |
| `gzip_encode(input :: Bytes) -> Bytes!String` | Writes one gzip member at level 3. Input can be empty or up to 16 MiB. |
| `gzip_decode(input :: Bytes, max_output_bytes :: Int) -> Bytes!String` | Decodes one or more concatenated gzip members. The inclusive output limit is 0 through 16 MiB across the entire stream. |
| `otlp_decode_logs(input :: Bytes, authenticated_project_id :: Int, received_at_ns :: Int) -> Bytes!String` | Decodes an uncompressed OTLP protobuf `ExportLogsServiceRequest` into a report and candidate `RawRecord` NDJSON. |

`ZSTD_OUTPUT_TOO_LARGE` means the decoded stream exceeds the caller's limit.
`ZSTD_INVALID_LIMIT` means the caller supplied a limit outside the supported
range. Empty wire input, malformed or truncated streams, and unsupported
frames return `ZSTD_DECODE_FAILED`. An oversized encode input returns
`ZSTD_INPUT_TOO_LARGE`. An encoder failure returns `ZSTD_ENCODE_FAILED`.

`gzip_decode` returns `GZIP_OUTPUT_TOO_LARGE` if the stream exceeds the limit
and `GZIP_INVALID_LIMIT` if the limit is outside the supported range. It
returns `GZIP_DECODE_FAILED` for empty wire input, malformed or truncated
members, checksum failures, and trailing garbage. A valid empty gzip member
decodes with a zero limit. `gzip_encode` returns `GZIP_INPUT_TOO_LARGE` for an
oversized input and `GZIP_ENCODE_FAILED` for an encoder failure.

## OTLP logs

`otlp_decode_logs` accepts binary protobuf. `otlp_decode_json_logs` accepts
OTLP JSON with lowerCamelCase fields, numeric enums, and hex trace and span
IDs. Both functions return the same report and candidate records.

The successful return is UTF-8. Its first line is a JSON report, followed by
one candidate `RawRecord` per line in export order. Every line ends with LF.
The report has one count per rejection reason. Each rejected record counts
once, in the order severity, timestamp, then size.

```json
{"accepted":1,"rejected":{"oversize":0,"timestamp_out_of_range":0,"severity_out_of_range":0}}
```

- The caller supplies `project_id` and `observed_ts` through the ABI. The
  gateway owns ingest-key scope checks and scrubbing before durable storage.
- String resource attributes `service.name`, `deployment.environment.name`,
  and `service.version` populate `service`, `env`, and `release`. Missing
  values default to empty strings.
- `ts` uses the event timestamp, then the OTLP observed timestamp, then the
  gateway receive time. A selected timestamp outside the signed 64-bit range
  or a severity outside 0 through 24 rejects the record.
- A string `code.file.path` and a positive integer `code.line.number` form
  `callsite`. The decoder also moves a positive `code.column.number` and a
  string `code.function.name` into that call site when present.
- The body uses JSON values, including nested values and signed 64-bit
  integers. Bytes use `{"$otlp_bytes":"<standard padded base64>"}`. Nonfinite
  doubles use the strings `NaN`, `Infinity`, and `-Infinity`. An empty
  `AnyValue` becomes JSON null.
- Log attributes keep string values as supplied. Other values use compact JSON
  text because `RawRecord.attrs` holds strings. The decoder prefixes log keys
  that start with `otlp.` with `otlp.log.attribute.` to reserve space for
  OTLP metadata. `otlp.resource.attributes` and `otlp.scope.attributes`
  hold JSON objects as text. Duplicate keys within an attribute set use the
  last value.
- Valid trace and span IDs use lowercase hex. Missing or invalid IDs are
  omitted. The low eight flag bits, exporter observation time, severity text,
  and event name are available under `otlp.log.*` when set. Scope names,
  versions, schema URLs, and dropped-attribute counts also use `otlp.*` keys.

The decoder accepts up to 1 MiB of input, 4,096 combined resource and scope
groups, and 4,096 records. Each candidate line can contain up to 64 KiB of JSON
excluding LF. Candidate NDJSON can total up to 8 MiB including LF, excluding the
report. Prost and serde_json bound nesting. A whole-export error returns no rows.

| Error | Meaning |
| --- | --- |
| `OTLP_INVALID_CONTEXT` | The project ID is outside 1 through 2³²−1, or the receive time is negative. |
| `OTLP_INPUT_TOO_LARGE` | The input exceeds 1 MiB. |
| `OTLP_TOO_MANY_GROUPS`, `OTLP_TOO_MANY_RECORDS` | The export exceeds a group or record limit. |
| `OTLP_DECODE_FAILED` | The input is malformed or exceeds the nesting limit. |
| `OTLP_OUTPUT_TOO_LARGE` | The candidate NDJSON exceeds 8 MiB. |
| `OTLP_INVALID_INPUT`, `OTLP_ENCODE_FAILED` | The ABI input is invalid or the decoder cannot serialize the result. |

The binary fixtures in `tests/fixtures` re-encode the upstream examples under
Apache-2.0. They use the official v1.8.0 message descriptors and convert the
examples' hexadecimal trace and span IDs to binary protobuf bytes.
[Logs example](https://github.com/open-telemetry/opentelemetry-proto/blob/v1.8.0/examples/logs.json) ·
[Events example](https://github.com/open-telemetry/opentelemetry-proto/blob/v1.8.0/examples/events.json) ·
[Service definition](https://github.com/open-telemetry/opentelemetry-proto/blob/v1.8.0/opentelemetry/proto/collector/logs/v1/logs_service.proto)

## Build and test

Install Rust 1.99.0 through rustup and use a C compiler for the target. The
codec and both Mesh runtime archives share Rust's standard library and default
unwind panic strategy. Build all three archives with the same rustc from the
[Bind Mesh toolchain](../../docs/mesh-pin.md). For a packaged toolchain, check
`mesh-pin.txt`, `build-toolchain.txt`, and `SHA256SUMS` before using its
`meshc` and runtime archives.

`build-native.sh` checks the active rustup compiler and any compiler override
from `RUSTC` or `CARGO_BUILD_RUSTC` before building or publishing an archive.
It invokes Cargo with the checked rustup compiler and disables compiler
wrappers for the archive build. Set `RUSTUP_TOOLCHAIN` to `1.99.0` or leave it
unset to use the package pin.

Run these commands from the Bind checkout with the pinned `meshc` on `PATH`.
For an unpacked toolchain, set `MESH_RT_LIB_PATH` and `MESH_TEST_RT_LIB_PATH`
to the absolute paths to its `libmesh_rt.a` and `libmesh_test_rt.a`.

```sh
rustup toolchain install 1.99.0 --profile minimal
(cd native/mesh-codec && cargo test --locked)
native/mesh-codec/build-native.sh
meshc test native/mesh-codec/tests
mkdir -p .build
meshc build native/mesh-codec/tests/smoke --output .build/codec-smoke
.build/codec-smoke
```

Use an explicit Rust target triple as the argument to `build-native.sh` when
cross-compiling with a toolchain for that target. Each run writes one target
entry to `mesh.toml`. The entry uses a package-relative path and a SHA-256
computed from the built archive. Identical archive bytes for the same target
produce identical manifests.

Add `mesh-codec` as a path dependency in the consuming project's `mesh.toml`
and import `Bindings.Codec`. The test project uses this same dependency setup.

## Run the Linux x86_64 check

The Linux x86_64 check builds the archive, runs the Rust and Mesh tests, and
builds and runs the smoke program against the normal Mesh runtime. Set
`MESHC` to the compiler path when it is outside `PATH`.

```sh
native/mesh-codec/check-linux-x86_64.sh
```
