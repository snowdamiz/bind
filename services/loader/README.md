# Loader configuration

`BIND_LOADER_REQUEST_WRITES` defaults to `false`. With writes enabled, a loader processes its earliest unsettled unit and hands the prepared manifest to the separate Mesh dispatcher. PostgreSQL checks target qualification at pin, handoff, and finish. The loader holds its shard lease through finish. [Dispatcher qualification](../../lib/loadwrite/README.md)

## PostgreSQL inputs

The PostgreSQL migration runner applies [the load policy migration](../../db/migrations/postgres/20261126215254_load_policy.up.sql) after the load-finish migration.

Each row in `loader_raw_snapshots` is an immutable published version. The greatest version is the current snapshot. Its `projects` object maps project IDs to `registry_empty` and `logs_retention_days`. The registry and retention publisher must supply the complete version in one insert. The loader pins the version and the relevant projects' retention with the unit and the shard's qualified target. A project with a populated registry requires a parser path before its unit can be pinned.

The project deletion authority supplies an explicit row in `loader_raw_project_states` for each project. It updates `deleted` from false to true when the project is deleted. The loader locks these rows during manifest preparation and first finish. The ledger uses the canonical billing size of each selected surviving record from the verified segment, and excludes records marked deleted at first finish. Person-level deletion, visibility, and physical removal require the deletion journal and its write-target coordination.

## Credentials

With `CREDENTIALS_DIRECTORY` set, the loader reads these credential files from that directory.

- `loader_database_url` connects as `bind_loader`.
- `r2_segments_access_key_id` and `r2_segments_secret_access_key` authorize the loader's object-store operations over TLS.
- `stream_register_database_url` and `stream_register_token` enable authenticated stream registration. Supply both to run that route.

ClickHouse credentials belong to the dispatcher. The loopback fixture passes disposable loader credentials through its environment and uses HTTP for MinIO.

## Local service check

`tests/process.py` provisions disposable PostgreSQL, MinIO, and ClickHouse replicas. It qualifies the fixture target through the dispatcher fixture and sends the same batch through two gateway processes so both copies reach the loader. It checks logs, marks, one ledger charge, and retirement of both streams. It takes the three executables built with the pinned compiler.

```sh
uv run --script services/loader/tests/process.py .build/bin/gateway .build/bin/loader .build/bin/dispatcher
```
