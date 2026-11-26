# Apply Bind migrations

Run `./scripts/migrate` with Python 3 and `psql` on `PATH`. Point the command at existing databases with roles that can run the migration SQL and write the migration history. Set `DATABASE_URL` to a libpq PostgreSQL URI and `CLICKHOUSE_URL` to a direct HTTP or HTTPS endpoint on one ClickHouse server.

```sh
export DATABASE_URL='postgresql://bind_migrator@127.0.0.1:5432/bind'
export CLICKHOUSE_URL='http://127.0.0.1:8123/'
export CLICKHOUSE_DATABASE=bind
export CLICKHOUSE_USER=bind_migrator
./scripts/migrate
```

In staging and production, run ClickHouse migrations as `bind_migrator` (`DEFAULT ROLE bind_migrator_role`, provisioned by `infra/config/roles/clickhouse/templates/init-roles.sql.j2`), not `bind_admin` or any runtime service user. Local development (`make migrate`) uses the local bootstrap user configured in `infra/local/`.

`psql` accepts the URI as its database argument. A password-free URI can use a libpq password file such as one supplied with `PGPASSFILE`. Set `CLICKHOUSE_PASSWORD` when the ClickHouse user requires a password. `CLICKHOUSE_DATABASE` and `CLICKHOUSE_USER` each default to `default`. Put ClickHouse credentials and database name in the environment variables shown above. The endpoint uses a 120-second socket timeout.

## Add a migration

Use a UTC timestamp with second precision and a lowercase description made of letters, digits, and underscores. The full name breaks ties when two additions have the same timestamp. Keep the original bytes of a recorded file, including whitespace and line endings. Append a new file for each change.

- PostgreSQL pairs live in `db/migrations/postgres`. Use matching `YYYYMMDDHHMMSS_name.up.sql` and `YYYYMMDDHHMMSS_name.down.sql` files. Use transaction-safe PostgreSQL statements and end each with a semicolon. Leave transaction control and `psql` commands outside the files. The runner takes a transaction-scoped advisory lock, verifies both SHA-256 digests, and runs pending up files in filename order. It commits the SQL and `public.bind_schema_migrations` together.
- ClickHouse DDL lives in `db/migrations/clickhouse`. Use `YYYYMMDDHHMMSS_name.sql` with one synchronous, replay-safe DDL statement per file. Use guards such as `CREATE TABLE IF NOT EXISTS` and `ADD COLUMN IF NOT EXISTS`. Keep data writes and background operations out of these files. The runner targets one `Atomic` database and uses `bind_schema_migrations` to record `started` and `applied` with the same SHA-256 digest. It finishes an interrupted file before starting other pending files in filename order.

The runner stops when a recorded file is missing or a checksum differs. A second successful run leaves migration history and application schema unchanged. The PostgreSQL phase commits before the ClickHouse phase starts. Use a new migration for schema changes associated with a release rollback. Provisioning and coordinating DDL across multiple ClickHouse servers is a separate operation.

## Recover a ClickHouse run

`bind_schema_migration_lock` serializes runners for the target database. A competing run exits with a lock error and can retry after the owner finishes. An interrupted client or an unknown HTTP outcome can leave the lock in place because the server may still be running the query. [ClickHouse HTTP interface](https://clickhouse.com/docs/interfaces/http)

1. Pause migration runs for the target and confirm the lock owner has stopped. Read the owner ID from the lock table's `comment` in `system.tables`.
2. On the same server, wait for every `system.processes` query ID starting with `bind-migrate-<owner-id>-` to disappear.
3. In the target database, run `DROP TABLE bind_schema_migration_lock SYNC`.
4. Run `./scripts/migrate` from the same checkout. The runner skips applied files and replays an unfinished file only with the recorded checksum.

If ClickHouse returns a SQL error, the runner releases the lock and keeps the `started` record. Resolve the SQL error's cause before retrying. If the original SQL itself needs correction, inspect the database for partial effects and reconcile the unfinished record before attempting changed SQL.

## Check migrations locally

- Run `python3 tests/migrations/verify.py` with Docker, Git, and `psql` available. The fixture runs PostgreSQL 18 and ClickHouse 26.3.72.6 on ephemeral loopback ports and removes its own containers when done. It verifies PostgreSQL reversal by executing the paired down files in reverse order inside a test transaction, checking the removed objects, and rolling back the test transaction.
- Run `python3 tests/migrations/verify_clickhouse_deployment.py` to verify the staged ClickHouse `26.3.72.6` deployment role separation (`bind_migrator` vs `bind_admin` vs least-privilege runtime users, clean apply + no-op replay via `scripts/migrate`, short-range and long-range profiles, restrictive tenant row policies, and `bind_project_quota`) against the rendered Ansible templates without XML `access_management=1`.
