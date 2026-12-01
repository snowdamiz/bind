#!/usr/bin/env bash
set -euo pipefail

# Applies all ClickHouse DDL migrations in db/migrations/clickhouse/ in sorted order.
# Executes each file as a single statement inside the target database context
# (matching scripts/migrate semantics).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
MIGRATIONS_DIR="${MIGRATIONS_DIR:-${REPO_ROOT}/db/migrations/clickhouse}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:?COMPOSE_PROJECT must be set}"
COMPOSE_FILE="${COMPOSE_FILE:-${SCRIPT_DIR}/docker-compose.yml}"
CLICKHOUSE_DATABASE="${CLICKHOUSE_DATABASE:-bind}"
CLICKHOUSE_USER="${CLICKHOUSE_USER:-default}"
CLICKHOUSE_PASSWORD="${CLICKHOUSE_PASSWORD:-}"

echo "Applying ClickHouse migrations from ${MIGRATIONS_DIR} (project=${COMPOSE_PROJECT}, db=${CLICKHOUSE_DATABASE})..."

shopt -s nullglob
files=("${MIGRATIONS_DIR}"/*.sql)
if [ "${#files[@]}" -eq 0 ]; then
  echo "ERROR: no .sql files found in ${MIGRATIONS_DIR}" >&2
  exit 1
fi

client_args=(--database "${CLICKHOUSE_DATABASE}" --user "${CLICKHOUSE_USER}")
if [ -n "${CLICKHOUSE_PASSWORD}" ]; then
  client_args+=(--password "${CLICKHOUSE_PASSWORD}")
fi

for f in "${files[@]}"; do
  echo "  -> $(basename "${f}")"
  docker compose -p "${COMPOSE_PROJECT}" -f "${COMPOSE_FILE}" exec -T clickhouse \
    clickhouse-client "${client_args[@]}" < "${f}"
done

echo "Applied ${#files[@]} ClickHouse migration files successfully."
