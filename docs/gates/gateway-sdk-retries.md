# T1.3.6 SDK batch retries

The gateway keeps up to 1,250,000 confirmed SDK batch identities per node.
Each identity combines the authenticated project ID and the lowercase SDK UUID.
An entry expires 10 minutes after the confirmed write. When the cache fills,
it evicts confirmations in insertion order. The loader owns durable batch
deduplication across nodes. [Ingest storage contract](../plan/06-ingest-storage.md)

## Local results

The compiled gateway ran against PostgreSQL 17.11 and private MinIO
(`0d7408fc9969`) on macOS arm64 with Mesh pinned at `61f423a8`. The
fixture downloaded the confirmed objects and compared them byte for byte
with the conditional PUTs. It checked that the failed slots were absent
in MinIO. [Gateway integration fixture](../../services/gateway/tests/run.py)

- The production entry point returned 200 for a confirmed SDK retry without
  another PUT. It also cached a confirmed append after reconciling a lost PUT
  response. Dropping both PUT attempts returned 503. Retrying the same ID then
  wrote one batch on a new stream, and another retry returned 200 from cache.
- With the same UUID sent to two projects, 350 requests waited for the two
  blocked PUTs and 10 received 503. One waiting client disconnected. The
  remaining requests received 200 after the writes committed. Each project
  had one stored record, one batch identity, and one trailer acceptance.
- An uppercase UUID hit the same entry. An unknown key returned 401, a
  scoped key with a mismatched service returned 403, and a revoked key
  returned 401 for a previously confirmed UUID.
- The injected clock produced a hit at 10 minutes minus one nanosecond and
  a new PUT at exactly 10 minutes. The next retry used the new confirmation.
- Identical OTLP exports wrote separate batches with distinct UUIDs. The
  production grouping checks also passed the 8 MB segment cap, heartbeat,
  and SIGTERM drain with close trailers.

## Replay

Use the pinned Mesh compiler and runtime, PostgreSQL tools, AWS CLI, zstd,
and Docker or a local MinIO binary. The `--sdk-retries` mode compiles the
gateway with a fixture clock closure. The normal gateway uses the
monotonic system clock.

```sh
native/mesh-codec/build-native.sh
mkdir -p .build
"${MESHC:-meshc}" build services/gateway --output .build/gateway
python3 -B services/gateway/tests/run.py .build/gateway
python3 -B services/gateway/tests/run.py .build/gateway --sdk-retries
python3 -B services/gateway/tests/run.py .build/gateway --otlp
```

Pass `--minio /path/to/minio` to use a local MinIO binary.
