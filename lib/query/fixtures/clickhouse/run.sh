#!/usr/bin/env bash
set -euo pipefail

fixture=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$fixture/../../../.." && pwd)
meshc=${MESHC:-"$root/.build/toolchain/bin/meshc"}
if [[ ! -x "$meshc" && -z ${MESHC:-} ]]; then
  meshc=meshc
fi
command -v "$meshc" >/dev/null

stage=$(mktemp -d)
compose_started=0
cleanup() {
  status=$?
  trap - EXIT
  if [[ $compose_started -eq 1 ]]; then
    "${compose[@]}" down --volumes >/dev/null || [[ $status -ne 0 ]] || status=1
  fi
  rm -rf -- "$stage"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

storage="$root"
if [[ -n ${STORAGE_REF:-} ]]; then
  git -C "$root" archive "$STORAGE_REF" db/migrations/clickhouse evals/storage | tar -x -C "$stage"
  storage="$stage"
fi

export COMPOSE_PROJECT="bind-query-$$"
export COMPOSE_FILE="$storage/evals/storage/docker-compose.yml"
compose=(docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE")
compose_started=1
"${compose[@]}" up --detach --wait --wait-timeout 70
MIGRATIONS_DIR="$storage/db/migrations/clickhouse" bash "$storage/evals/storage/apply_migrations.sh"
BIND_QUERY_TEST_ENDPOINT="http://$("${compose[@]}" port clickhouse 8123)/"
export BIND_QUERY_TEST_ENDPOINT
BIND_QUERY_TEST_BASE_NS=$(python3 -B "$fixture/verify.py" "$storage/evals/storage")
export BIND_QUERY_TEST_BASE_NS
"$meshc" test "$fixture/mesh"
python3 -B "$fixture/verify.py" "$storage/evals/storage" --verify
