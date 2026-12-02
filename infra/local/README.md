# Bind's local development stack (T0.2.1)

This Compose project is **only for local development**. All published container
ports bind to `127.0.0.1`, and the images are locked to the versions/digests
used by Bind's database and historical local qualification.

| Dependency | Local endpoint |
| --- | --- |
| PostgreSQL 18.7 | `127.0.0.1:5432` |
| ClickHouse 26.3.72.6 | `127.0.0.1:8123` (HTTP), `127.0.0.1:9002` (native) |
| MinIO (pinned Chainguard image) | `127.0.0.1:9000` (S3), `127.0.0.1:9001` (console) |

ClickHouse uses embedded Keeper, the `SQL_` settings prefix, strict access
control and the `hot_cold` storage policy (local disk for the cold volume).
The stack applies **the same versioned migrations** in `db/migrations/` through
`scripts/migrate`; there is no separate local application schema. The pinned
MinIO client creates private `segments`, `backups` and `exports` buckets.

On a fresh PostgreSQL volume, the image entrypoint provisions the restricted
Bind roles before any migration runs. `bind_migrator` owns the local database
and runs migrations using `BIND_MIGRATOR_PASSWORD`. `POSTGRES_USER` remains the
bootstrap administrator; do not set it to one of the reserved Bind role names.
The runtime roles (including `bind_loader`) have no initial passwords or
administrative privileges; migrations supply their application grants.

The bootstrap runs only on an empty PostgreSQL data directory, so normal
restarts preserve roles and data. A volume created before this role bootstrap
cannot safely be migrated by this helper as-is. Keep that volume and use a
new `COMPOSE_PROJECT_NAME` (and free ports if the old project is running).
Back up and explicitly migrate any needed local data; no automatic ownership
transfer or deletion of existing volumes is attempted.

## Run the stack

Install the pinned Mesh toolchain, Docker Compose v2, Python 3, `psql` and
`curl` on your development host.

```sh
make dev
```

This first checks the native service ports, builds the four Mesh services, waits
for the three Compose dependencies to be healthy, initializes the private
buckets, applies the canonical database migrations and starts the Mesh
processes in the foreground. The direct host health endpoints are:

- `http://127.0.0.1:8081/healthz` (gateway)
- `http://127.0.0.1:8082/healthz` (api)
- `http://127.0.0.1:8083/healthz` (loader)
- `http://127.0.0.1:8084/healthz` (worker)

Both the published container ports and the native service listeners use
`127.0.0.1`. The supervisor sets `HTTP_BIND_ADDRESS=127.0.0.1` for every
child, even if the parent environment supplies a different address. The
pinned Mesh runtime binds that address directly; no proxy is involved.
The local-stack gate inspects the actual listener addresses as well as
checking the health responses.

In another terminal, run:

```sh
make smoke
```

The smoke checks HTTP 200 and the exact expected service names directly and
uses the local MinIO client to write a unique fixture record, read and compare
its bytes, and delete the object. These are health-only Mesh stubs; the
MinIO check is **not** an ingest-to-storage pipeline test.

Ctrl-C stops the foreground Mesh services with bounded shutdown. If a service
exits unexpectedly, the supervisor stops the others. Stop the Docker
dependencies separately with `make dev-down` (data volumes are retained).

## Local overrides

Copy `.env.example` to `.env` in this directory for Compose configuration, or
export the variables in your shell. The local migration helper derives its
loopback endpoints, database names, and credentials from the resolved Compose
configuration; do not supply production endpoints or credentials. The normal
`make migrate` command remains independently configurable as documented in
[`scripts/migrate.md`](../../scripts/migrate.md).

To override native health ports, export `GATEWAY_PORT`, `API_PORT`,
`LOADER_PORT` or `WORKER_PORT` in both terminals (Compose's `.env` is not sourced
by the host supervisor). Ports must be valid, different and unoccupied. Use
the same Compose project and overrides for all local commands.

For dependency-only inspection or troubleshooting, from the repository root:

```sh
local_compose() {
    docker compose --project-directory "$PWD/infra/local" -f "$PWD/infra/local/compose.yml" "$@"
}
local_compose config --quiet
local_compose up -d --wait --wait-timeout 180 postgres clickhouse minio
local_compose run --rm --no-deps -T minio-init
local_compose config --format json | infra/local/migrate
local_compose --profile init down --remove-orphans
```

Only use a local Docker engine. Do not expose this development stack to
the internet. To discard **local** data as well, add `--volumes` to the
`down` command.

The Make targets reject TCP/SSH/other remote Docker endpoints before changing
containers. Only a local Unix socket or Windows named pipe is accepted.
