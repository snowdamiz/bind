# Gateway durable batch writer

Build with the pinned Mesh compiler and the native codec archive for the
target. Run the build commands from the repository root.

```sh
native/mesh-codec/build-native.sh
mkdir -p .build
meshc build services/gateway --output .build/gateway
```

The gateway serves `GET /healthz`. With all ingest settings present, it also
serves `POST /v1/batch` using the PostgreSQL key snapshot and the grouped
object-store sink.

| Setting | Value |
| --- | --- |
| `HTTP_PORT` | HTTP listen port, defaults to 8081 |
| `BIND_GATEWAY_ID` | Stable identifier for the gateway instance |
| `BIND_SHARD_COUNT` | Number of shards, defaults to 1 |
| `BIND_GATEWAY_PG_URL` | PostgreSQL connection URL for `bind_gateway` |
| `BIND_LOADER_REGISTER_ORIGIN` | Loader origin, with optional `{shard}` substitution for shard-specific routing |
| `BIND_STREAM_REGISTER_TOKEN` | Shared token also configured on the loader |
| `BIND_R2_ENDPOINT` | HTTPS object-store origin, or loopback HTTP for local testing |
| `BIND_R2_SEGMENTS_BUCKET` | Private segments bucket |
| `BIND_R2_REGION` | Signing region, defaults to `auto` |
| `BIND_R2_ACCESS_KEY_ID` | Segments access key ID |
| `BIND_R2_SECRET_ACCESS_KEY` | Segments secret access key |

When systemd supplies `CREDENTIALS_DIRECTORY`, put the PostgreSQL URL,
registration token, access key ID and secret access key in its
`gateway_pg_url`, `stream_register_token`, `r2_segments_access_key_id`
and `r2_segments_secret_access_key` files respectively.

The writer registers each stream through `POST /internal/streams/register`
with a Bearer token and a JSON body containing `shard`, `gateway_id` and
`boot_id`. The response carries `flush_floor_ns` as a decimal string.
`GatewayBatch.start_grouped_sink` accepts that operation as an injected
`RegisterStream` function and returns an `Ingest.DurableSink`.

The gateway limits the node to 350 pending batches and budgets 32 MB for
their encoded records and trailer allowance. A shard flushes by 500 ms,
when another batch would exceed 8 MB, or under node-wide queue pressure.
One writer owns each shard's stream cursor. It advances after a successful
conditional PUT or an exact match on reconciliation. After an unresolved
append it abandons the prefix for loader settlement and registers a new
stream. An idle stream writes a heartbeat after 30 seconds. On SIGTERM the
HTTP server drains and the writers append a final trailer with `closed`
set.

Run the focused check with PostgreSQL client and server tools, Docker,
AWS CLI and zstd on `PATH`.

```sh
python3 -B services/gateway/tests/run.py .build/gateway
```

The check provisions disposable PostgreSQL and private MinIO. Its
registration fixture uses the loader's HTTP contract and its forwarding
proxy can hold writes, lose responses or drop requests before committing.

Pass `--loader /path/to/loader` to also check registration against the real
loader service and its PostgreSQL metadata. Pass `--minio /path/to/minio`
to use a local MinIO binary in place of the pinned Docker image.
