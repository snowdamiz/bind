#!/usr/bin/env bash
set -euo pipefail

# Applies all ClickHouse DDL migrations in db/migrations/clickhouse/ in sorted order.
# Uses clickhouse-client inside the running compose service (or CH_URL over HTTP if set).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
MIGRATIONS_DIR="${MIGRATIONS_DIR:-${REPO_ROOT}/db/migrations/clickhouse}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:?COMPOSE_PROJECT must be set}"
COMPOSE_FILE="${COMPOSE_FILE:-${SCRIPT_DIR}/docker-compose.yml}"

echo "Applying ClickHouse migrations from ${MIGRATIONS_DIR} (project=${COMPOSE_PROJECT})..."

shopt -s nullglob
files=("${MIGRATIONS_DIR}"/*.sql)
if [ "${#files[@]}" -eq 0 ]; then
  echo "ERROR: no .sql files found in ${MIGRATIONS_DIR}" >&2
  exit 1
fi

for f in "${files[@]}"; do
  echo "  -> $(basename "${f}")"
  docker compose -p "${COMPOSE_PROJECT}" -f "${COMPOSE_FILE}" exec -T clickhouse \
    clickhouse-client --multiquery < "${f}"
done

echo "Applied ${#files[@]} ClickHouse migration files successfully."
