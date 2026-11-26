# Bind Local Development Dependencies (`infra/local`)

Docker Compose definition for Bind's local development dependencies (T0.2.1):

- **PostgreSQL 18.7** (`postgres:18.7`) on `127.0.0.1:${BIND_POSTGRES_PORT:-5432}`
- **ClickHouse 26.3.72.6** (`clickhouse/clickhouse-server:26.3.72.6`) on `127.0.0.1:${BIND_CLICKHOUSE_HTTP_PORT:-8123}` (HTTP) and `127.0.0.1:${BIND_CLICKHOUSE_NATIVE_PORT:-9002}` (native TCP)
- **MinIO** (pinned Chainguard `minio` + `minio-client` private bucket init for `segments`, `backups`, `exports`) on `127.0.0.1:${BIND_MINIO_API_PORT:-9000}` (S3 API) and `127.0.0.1:${BIND_MINIO_CONSOLE_PORT:-9001}` (console)
- **Envoy** (`envoyproxy/envoy:v1.39.6`) on `127.0.0.1:${BIND_ENVOY_PORT:-8080}` (HTTP/1.1, WebSocket, and HTTP/2 `h2c` OTLP/gRPC reverse bridge; see [envoy/README.md](envoy/README.md)) and `127.0.0.1:${BIND_ENVOY_ADMIN_PORT:-9901}` (admin `/ready`)

Native Mesh services (`gateway` 8081, `api` 8082, `loader` 8083, `worker` 8084) run on the host and are managed by the parent `Makefile` and `scripts/dev-services`. Envoy routes public paths to `host.docker.internal:8081` (`gateway`) and `host.docker.internal:8082` (`api`), using `extra_hosts: host.docker.internal:host-gateway` for Linux compatibility.

## Usage

```sh
# Validate resolved Compose configuration
docker compose -f infra/local/compose.yml config

# Start dependencies and wait for health checks and private MinIO bucket init
docker compose -f infra/local/compose.yml up -d --wait

# Override loopback ports if defaults (for example, 8080) are occupied on the host
BIND_ENVOY_PORT=18080 docker compose -f infra/local/compose.yml up -d --wait

# Stop and remove containers (add -v to also remove local data volumes)
docker compose -f infra/local/compose.yml down

# Run the isolated T1.3.3 Envoy OTLP/gRPC reverse-bridge fixture test
node infra/local/envoy/test_otlp_grpc_bridge.mjs
```

Copy `infra/local/.env.example` to `infra/local/.env` (gitignored) to persist local overrides.
