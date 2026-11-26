# Local Envoy OTLP/gRPC Reverse Bridge (`infra/local/envoy`, T1.3.3)

Local Envoy v1.39.6 front-proxy configuration and isolated end-to-end fixture test for task **T1.3.3** (`docs/plan/06-ingest-storage.md`, `docs/plan/21-task-breakdown.md`).

## What `envoy.yaml` configures

- **HTTP/1.1 + WebSocket + HTTP/2 (`h2c` prior knowledge)** on `:8080` (`codec_type: AUTO`, explicit `http2_protocol_options` with `max_concurrent_streams: 512`), plus admin `/ready` and `/stats` on `:9901`.
- **OTLP/gRPC reverse bridge** (`envoy.filters.http.grpc_http1_reverse_bridge`, `content_type: application/x-protobuf`, `withhold_grpc_frames: true`):
  - Bridges `POST /opentelemetry.proto.collector.logs.v1.LogsService/Export` (`application/grpc` and `application/grpc+proto`) to HTTP/1.1 `POST /otlp/v1/logs` on `bind_gateway`.
  - Maps `grpc-encoding: gzip` to `content-encoding: gzip` on the bridged route so compressed OTLP/gRPC exports reach `/otlp/v1/logs` with standard HTTP gzip headers.
  - Explicitly disables `grpc_http1_reverse_bridge` via `FilterConfigPerRoute` on all non-gRPC routes (`/v1/batch`, `/otlp/v1/logs`, `/v1/ws`, `/ws/`, `/v1/`, `/api/`, `/webhooks/`, and the `404` fallback).
- **1 MiB request body limit** (`envoy.filters.http.buffer`, `max_request_bytes: 1048576`):
  - Placed **before** `grpc_http1_reverse_bridge` so oversize gRPC requests (`> 1,048,571` protobuf bytes + `5`-byte gRPC frame) receive a clean `Payload Too Large` reply at Envoy without hitting upstream.
- **Shared gateway concurrency cap & Mesh HTTP/1.1 contract** (`bind_gateway` cluster):
  - `max_connections: 400`, `max_requests: 400`, `max_pending_requests: 128`, `max_retries: 16` shared across `/v1/batch`, `/otlp/v1/logs`, and bridged OTLP/gRPC (`LogsService/Export`).
  - `max_requests_per_connection: 1` matching Mesh's HTTP/1.1 `Connection: close` behavior until M3.

## Running the isolated checks

Requires Docker (with `envoyproxy/envoy:v1.39.6`), Node.js, and `openssl` (for ephemeral test-only TLS certificates generated in `os.tmpdir()`). No running `make dev` stack, staging host, or credentials are required.

```sh
# 1. Validate infra/local/envoy/envoy.yaml directly with pinned Envoy v1.39.6
docker run --rm \
  -v "$PWD/infra/local/envoy/envoy.yaml:/etc/envoy/envoy.yaml:ro" \
  envoyproxy/envoy:v1.39.6@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed \
  --mode validate -c /etc/envoy/envoy.yaml

# 2. Run the isolated end-to-end fixture suite (h2c, TLS+ALPN h2, real OTLP protobuf
#    request/response framing, gzip, error status mapping, 1 MiB cap, and 400-slot
#    HTTP+gRPC concurrency intersection)
node infra/local/envoy/test_otlp_grpc_bridge.mjs
```

## Upstream contract for T1.3.2 (`POST /otlp/v1/logs`)

Until T1.3.2 lands, `test_otlp_grpc_bridge.mjs` runs against a local HTTP/1.1 fixture upstream that decodes real `ExportLogsServiceRequest` protobuf payloads and emits real `ExportLogsServiceResponse` payloads. When T1.3.2 implements `/otlp/v1/logs`, it must satisfy two requirements for bridged OTLP/gRPC clients:

1. **Success (`200 OK`):** return `Content-Type: application/x-protobuf` with an empty body (full success) or a serialized `ExportLogsServiceResponse` (`partial_success`).
2. **Errors (`400`, `401`, `429`, `503`):** when the request carried `Accept: application/x-protobuf` (or `Content-Type: application/x-protobuf`), return `Content-Type: application/x-protobuf` on non-`200` responses as well (including `Retry-After` on `429`/`503`). Returning `application/json` or `text/plain` causes Envoy's `grpc_http1_reverse_bridge` to discard `Retry-After` and overwrite the status with `grpc-status: 2 (UNKNOWN)`.

## Verified `grpc_http1_reverse_bridge` limitations and clear fallbacks

The fixture test explicitly verifies both what Envoy's documented `grpc_http1_reverse_bridge` primitive handles and where the Envoy filter itself hits hard limits:

| Behavior | Verified result in Envoy v1.39.6 | Impact |
| --- | --- | --- |
| Unary OTLP `LogsService/Export` (h2c & TLS ALPN `h2`) | Full success (`0`-byte response -> 5-byte gRPC frame) and `partial_success` protobuf round-trip with `grpc-status: 0` | Works as designed |
| Upstream `401` / `429` / `503` with `application/x-protobuf` | Maps to `UNAUTHENTICATED (16)` / `UNAVAILABLE (14)` and preserves `Retry-After` | Works as designed (requires T1.3.2 `application/x-protobuf` on errors) |
| Upstream `400` with `application/x-protobuf` | Maps to `INTERNAL (13)` instead of OTLP's `INVALID_ARGUMENT (3)` | Non-retryable either way, but non-canonical gRPC code |
| Upstream `429` / `503` with `application/json` | Rewritten to `UNKNOWN (2)` (`unsupported content-type application/json`); `Retry-After` dropped | Breaks OTLP client retry if T1.3.2 returns JSON on protobuf requests |
| **Envoy local replies** (circuit-breaker `503` overflow, connect failure `503`, timeout `504`) | Envoy formats local reply as `application/grpc` (`grpc-status: 14`), then `grpc_http1_reverse_bridge` intercepts it and overwrites it to `UNKNOWN (2)` (`unsupported content-type application/grpc`) | **OTLP/gRPC clients do not retry `UNKNOWN (2)` on proxy overload** |
| **`grpc-encoding: gzip`** with uncompressed frame (`Compressed-Flag = 0x00`) | `withhold_grpc_frames: true` strips the 5-byte frame header without inspecting byte 0; route-level `content-encoding: gzip` still fires, causing upstream gunzip `400` -> `INTERNAL (13)` | Works for standard OTel compressed frames (`flag = 0x01`), fails for `grpc-encoding: gzip` + `flag = 0x00` |
| **`max_pending_requests` with `max_requests_per_connection: 1`** | Every new HTTP/1.1 connection briefly uses 1 pending slot during TCP connect; bursts above `max_pending_requests` (`128` local, `100` staging template) can overflow before `400` active slots fill | Resolved when Mesh gains keep-alive (M3) or if `max_pending_requests` is sized >= burst concurrency |

### Fallback path if these limitations block OTLP/gRPC clients

1. **Immediate Envoy-only mitigation (for overload `grpc-status: 14`):** Insert a route-scoped `envoy.filters.http.lua` filter (`LuaPerRoute` on `/opentelemetry.proto.collector.logs.v1.LogsService/Export`) between `grpc_http1_reverse_bridge` and `router` that rewrites Envoy local `application/grpc` replies (`grpc-status: 14`/`4`) to HTTP `503`/`504` with `content-type: application/x-protobuf` before `grpc_http1_reverse_bridge::encodeHeaders` runs, preserving `grpc-status: 14 (UNAVAILABLE)` for OTLP retries.
2. **Bounded protocol adapter fallback (if full OTLP/gRPC spec fidelity is required before Mesh HTTP/2):** Replace `grpc_http1_reverse_bridge` on `LogsService/Export` with a small stateless loopback HTTP/2 gRPC-to-HTTP/1.1 shim behind Envoy (`h2 -> h2 -> HTTP/1.1 /otlp/v1/logs`) that inspects per-frame `Compressed-Flag` (`0x00`/`0x01`), maps `400 -> INVALID_ARGUMENT (3)`, `429 -> RESOURCE_EXHAUSTED (8)` / `UNAVAILABLE (14)` with `google.rpc.Status` + `RetryInfo`, and never clobbers Envoy local replies.
3. **Long-term native fallback:** Once `vendor/mesh` adds native HTTP/2 server support, proxy `LogsService/Export` natively (`h2 -> h2`) from Envoy to `gateway` and remove `grpc_http1_reverse_bridge`.
