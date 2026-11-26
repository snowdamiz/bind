# T1.3.2 OTLP HTTP logs

The [gateway test](../../services/gateway/tests/run.py) runs the production Mesh
gateway against a disposable PostgreSQL key table and a private MinIO bucket.
Its stream registrar implements the loader's HTTP registration contract. The
storage proxy records, delays, or drops signed conditional PUTs. The test
downloads each acknowledged object from MinIO and compares it with the bytes
from the PUT.

## Checks

- The gateway decodes the canonical protobuf logs and events fixtures and
  persists their normalized records. It supports identity and gzip encodings.
- The mixed JSON export returns five rejected logs and writes one record. The
  rejected logs exceed the record size limit, use an invalid severity or
  timestamp, violate the key scope, or carry sensitive identity metadata.
  The accepted row uses the project ID from PostgreSQL and contains the
  scrubbed body and attributes, the call site, and exact nanosecond and
  correlation fields. The request stays pending while its PUT is held.
- The protobuf partial-success response contains the count of rejected logs.
  Dropping both PUT attempts for that export returns a protobuf Status with
  HTTP 503 and Retry-After. The associated object key is absent in MinIO.
- Missing, unknown, and revoked keys fail authentication. Malformed JSON,
  protobuf, and gzip payloads and each input or normalization limit are covered.
  Empty exports acknowledge without creating a batch.
- The Swift 2.6.0 OTLP HTTP exporter sends gzip protobuf directly to the gateway.
  The Node 0.301.2 OTLP HTTP exporters send chunked gzip JSON and protobuf
  through a loopback buffer that forwards the original bodies with
  Content-Length. The test checks the normalized, scrubbed rows in MinIO.

## Local replay

The check uses Mesh source `61f423a8` and its matching macOS runtime archives,
Rust 1.99.0, PostgreSQL 17.11, and the MinIO image pinned in the repository. Exporter runs use Node 26.13.1 and Swift 6.4.2. See the
[gateway README](../../services/gateway/README.md) for the locked exporter
fixtures and replay commands.

```sh
cargo test --locked --manifest-path native/mesh-codec/Cargo.toml
meshc test native/mesh-codec/tests
MESHC=meshc python3 -B tests/ingest/run.py
```

The Rust tests compare JSON and protobuf normalization, including 64-bit
timestamps and nested values, and decode the protobuf response with Prost.
The pinned Mesh tests exercise the codec ABI. The SDK HTTP fixture verifies
the shared auth, gzip and receipt path with the existing SDK contract.

Mesh closes oversized HTTP frames and chunked requests before routing. Its
OTLP route returns a matching 413 for oversized decoded bodies and
normalization overruns. The repository configures Envoy buffering at the
edge. The local Envoy container launch timed out during this check, so the
Node replay uses the loopback buffer.
[OTLP HTTP specification](https://opentelemetry.io/docs/specs/otlp/#otlphttp)
