# ClickHouse DDL Migrations

Versioned, timestamped ClickHouse DDL for Bind (Plan §6 & §9), verified by the T0.3.8 storage spike and integrated with `scripts/migrate` in T1.1.3.

## Pinned ClickHouse Version

- Image: `clickhouse/clickhouse-server:26.3.72.6` (26.3 LTS, multi-arch `amd64` + `arm64`)
- Verified digest: `sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`
- Minimum required version: `26.2+` (GA inverted `text` index and deduplicating async inserts)

## Required Server Configuration

All ClickHouse nodes (local dev, staging, and production) must configure:

1. `<custom_settings_prefixes>SQL_</custom_settings_prefixes>` for tenant-scoped row policies (§9 Layer 3).
2. `<access_control_improvements>` with `<throw_on_unmatched_row_policies>true</throw_on_unmatched_row_policies>`, `<select_from_system_db_requires_grant>true</select_from_system_db_requires_grant>`, `<select_from_information_schema_requires_grant>true</select_from_information_schema_requires_grant>`, and `<readonly_restricts_set_role>true</readonly_restricts_set_role>`.
3. Keeper (3-node Keeper ensemble in staging/prod; embedded single-node Keeper in local dev) plus `default_replica_path` / `default_replica_name` macros so `ENGINE = ReplicatedMergeTree` applies identically across environments.
4. Storage policy `hot_cold` with `hot` (NVMe) and `cold` (object storage disk in staging/prod, local cold disk in local dev).

See [infra/local/clickhouse/config.d/bind-local.xml](../../infra/local/clickhouse/config.d/bind-local.xml) and [evals/storage/config.d/bind.xml](../../evals/storage/config.d/bind.xml) for the verified single-node configurations.

## Migration Convention

- Each change is a new timestamped `.sql` file (`YYYYMMDDHHMMSS_<description>.sql`) containing **exactly one synchronous, replay-safe DDL statement**, executed by `scripts/migrate` (`make migrate`) against the target `Atomic` database (`CLICKHOUSE_DATABASE`).
- All table, materialized view, grant, and row-policy statements use the runner's database context (`currentDatabase()`), never hardcoding `bind.` or `CREATE DATABASE`.
- Every statement is idempotent (`IF NOT EXISTS` or natively idempotent `GRANT`). Re-applying via `make migrate` produces no schema or history drift.
- Service users (`bind_chat`, `bind_dash`, `bind_load`, `bind_backfill`, `bind_admin`) and their credentials are provisioned per environment and granted the roles defined in `20261126000011`–`20261126000015`. Permissive system row policies (`20261126000021`, `000023`, `000025`, `000027`) target only `bind_admin_role` and `bind_load_role`, failing closed for any unmatched user or role.
- `project_id` is `UInt32` in ClickHouse, matching PostgreSQL positive `UInt32`-compatible `bigint` project IDs (`1..4294967295`). Row policies enforce `accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0` to prevent silent 32-bit integer wrap-around.
