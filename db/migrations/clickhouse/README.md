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
4. Storage policy `hot_cold` with `hot` (`default` NVMe disk) and `cold` (object storage disk in staging/prod, local cold disk in local dev).

See [infra/local/clickhouse/config.d/bind-local.xml](../../infra/local/clickhouse/config.d/bind-local.xml), [infra/config/roles/clickhouse/templates/](../../infra/config/roles/clickhouse/templates/), and [evals/storage/config.d/bind.xml](../../evals/storage/config.d/bind.xml) for the verified configurations.

## Migration Identity & Role Separation

Staging and production nodes separate privileged migration provisioning from database-scoped disaster recovery and least-privilege runtime roles (defined in [infra/config/roles/clickhouse/templates/init-roles.sql.j2](../../infra/config/roles/clickhouse/templates/init-roles.sql.j2)):

- **`bind_migrator` (`DEFAULT ROLE bind_migrator_role`)**: Explicit deployment/migration identity used by `scripts/migrate` in staging/production (never held by any application service). Receives only the minimal granular grants required by `scripts/migrate` and `db/migrations/clickhouse/*.sql`: `ALL ON bind.* WITH GRANT OPTION`, `SELECT ON system.databases`, and `CREATE/ALTER/SHOW` on `ROLE`, `SETTINGS PROFILE`, and `QUOTA` (no `CREATE/ALTER/DROP USER`, no `ROLE ADMIN`, no XML `access_management=1`, and no permissive row policy on tenant tables).
- **`bind_admin` (`DEFAULT ROLE bind_admin_role`)**: Database-scoped disaster-recovery identity (`ALL ON bind.*` without `WITH GRANT OPTION`, plus permissive row policies). Cannot execute role, profile, grant, or quota DDL. Never held by any application service.
- **Runtime read/write users**: Bound strictly to a single `DEFAULT ROLE` per user (`bind_chat` → `bind_chat_role`, `bind_chat_long` → `bind_chat_long_range_role`, `bind_dash` → `bind_dash_role`, `bind_dash_long` → `bind_dash_long_range_role`, `bind_load` → `bind_load_role`, `bind_backfill` → `bind_backfill_role`, `ops_agent` → `ops_agent_role`). Distinct short-range and long-range users are required because ClickHouse locks `CONST` profile limits and `readonly_restricts_set_role=true` blocks runtime role/profile switching (and HTTP `?role=` does not apply the switched role's `SETTINGS PROFILE`).

## Migration Convention

- Each change is a new timestamped `.sql` file (`YYYYMMDDHHMMSS_<description>.sql`) containing **exactly one synchronous, replay-safe DDL statement**, executed by `scripts/migrate` (`make migrate`) against the target `Atomic` database (`CLICKHOUSE_DATABASE`).
- All table, materialized view, grant, and row-policy statements use the runner's database context (`currentDatabase()`), never hardcoding `bind.` or `CREATE DATABASE`.
- Every statement is idempotent (`IF NOT EXISTS`, `ALTER ...` convergence, or natively idempotent `GRANT`). Re-applying via `make migrate` or `scripts/migrate` produces no schema or history drift.
- Runtime roles (`bind_chat_role`, `bind_chat_long_range_role`, `bind_dash_role`, `bind_dash_long_range_role`, `bind_load_role`, `bind_backfill_role`) and their `CONST` settings profiles, `SELECT`/`INSERT` grants, restrictive tenant row policies, and `bind_project_quota` are managed exclusively by versioned migrations (`20261126000006`–`000028` and `20261126223001`–`223011`). Permissive system row policies (`20261126000021`, `000023`, `000025`, `000027`) target only `bind_admin_role` and `bind_load_role`, failing closed for any unmatched user or role.
- `project_id` is `UInt32` in ClickHouse, matching PostgreSQL positive `UInt32`-compatible `bigint` project IDs (`1..4294967295`). Row policies enforce `accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0` to prevent silent 32-bit integer wrap-around.
