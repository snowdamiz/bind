#!/usr/bin/env bash
set -euo pipefail

# Reproducible runner for T0.3.8 (Bind Storage Spike) on pinned ClickHouse 26.3.72.6 LTS.
# Uses an isolated Docker Compose project name and ephemeral localhost ports.
#
# Default is offline planning (no Docker, queries, synthetic data or report writes).
# Execution creates and destroys a disposable local ClickHouse instance.
# Examples:
#   # Full 100 GB T0.3.8 run (requires sufficient host disk & Docker RAM; disk guard checks first):
#   ./evals/storage/run_spike.sh --execute --raw-gb 100 --out-dir /tmp/bind-storage-100gb
#
#   # Scaled local verification run (clearly labeled as SCALED_LOCAL_RUN, never presented as full):
#   ./evals/storage/run_spike.sh --execute --raw-gb 5 --out-dir /tmp/bind-storage-5gb
#
#   # Witness functional suite only (tenant isolation, TTL/tiering, TEXT index, slot vs map, ingest):
#   ./evals/storage/run_spike.sh --execute --skip-bench

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
COMPOSE_PROJECT="bind-storage-spike-$$"

RAW_GB="1.5"
RAW_EXPLICIT=0
EXECUTE=0
DRY_RUN=0
ANCHOR_UTC="$(date -u +%F)"
WORKERS="4"
BATCH_ROWS="100000"
MAP_MAX_GB="1.0"
MIN_FREE_GB="25.0"
SKIP_BENCH="0"
CANONICAL_MIGRATE=0
ALLOW_LOW_DISK="0"
BOUNDED_WIDE_PARTS="0"
OUT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --raw-gb|--workers|--batch-rows|--map-max-gb|--min-free-gb|--anchor-utc|--out-dir)
      if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
        echo "Missing value for $1" >&2
        exit 2
      fi
      ;;
  esac
  case "$1" in
    --execute) EXECUTE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --anchor-utc) ANCHOR_UTC="$2"; shift 2 ;;
    --raw-gb) RAW_GB="$2"; RAW_EXPLICIT=1; shift 2 ;;
    --workers) WORKERS="$2"; shift 2 ;;
    --batch-rows) BATCH_ROWS="$2"; shift 2 ;;
    --map-max-gb) MAP_MAX_GB="$2"; shift 2 ;;
    --min-free-gb) MIN_FREE_GB="$2"; shift 2 ;;
    --skip-bench) SKIP_BENCH="1"; shift ;;
    --canonical-migrate) CANONICAL_MIGRATE=1; shift ;;
    --allow-low-disk) ALLOW_LOW_DISK="1"; shift ;;
    --bounded-wide-parts) BOUNDED_WIDE_PARTS="1"; shift ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '3,18p' "$0"
      echo "Flags: --dry-run (default), --execute, --raw-gb [0.0003..100], --map-max-gb [0..1],"
      echo "       --batch-rows 1005..100000, --workers 1..8, --anchor-utc YYYY-MM-DD,"
      echo "       --min-free-gb, --allow-low-disk, --skip-bench, --canonical-migrate, --out-dir (fresh directory)"
      echo "       --bounded-wide-parts (disposable <=0.01 GB / <=40000 rows measurement only)"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "$EXECUTE" == 1 && ( "$DRY_RUN" == 1 || ( "$SKIP_BENCH" == 0 && "$RAW_EXPLICIT" == 0 ) ) ]]; then
  echo "Execution requires --execute and explicit --raw-gb (or --skip-bench), without --dry-run" >&2
  exit 2
fi
if [[ "$EXECUTE" == 1 && "$CANONICAL_MIGRATE" == 1 ]]; then
  : "${DATABASE_URL:?Use a disposable PostgreSQL DATABASE_URL for --canonical-migrate}"
fi
if [[ "$EXECUTE" == 1 && "$ANCHOR_UTC" != "$(date -u +%F)" ]]; then
  echo "Execution requires today's UTC anchor to prevent fixture TTL expiry" >&2
  exit 2
fi

# The stdlib Go program is the single source of numeric bounds. Planning is
# offline even for a full target and does not construct a batch.
BENCH_ARGS=(
  --raw-gb "$RAW_GB"
  --workers "$WORKERS"
  --batch-rows "$BATCH_ROWS"
  --map-max-gb "$MAP_MAX_GB"
  --min-free-gb "$MIN_FREE_GB"
  --anchor-utc "$ANCHOR_UTC"
)
if [[ "$ALLOW_LOW_DISK" == 1 ]]; then
  BENCH_ARGS+=(--allow-low-disk)
fi
if [[ "$BOUNDED_WIDE_PARTS" == 1 ]]; then
  BENCH_ARGS+=(--bounded-wide-parts)
fi
run_bench() {
  (cd "${SCRIPT_DIR}/bench" && GOTOOLCHAIN=local GOWORK=off GOPROXY=off GOSUMDB=off go run . "$@")
}
PLAN_ARGS=(--dry-run)
if [[ "$EXECUTE" == 1 && "$SKIP_BENCH" == 0 ]]; then
  PLAN_ARGS+=(--check-disk)
fi
run_bench "${PLAN_ARGS[@]}" "${BENCH_ARGS[@]}"

MIGRATIONS_DIR="${SCRIPT_DIR}/../../db/migrations/clickhouse"
shopt -s nullglob
migration_files=("${MIGRATIONS_DIR}"/*.sql)
if [[ "${#migration_files[@]}" == 0 ]]; then
  echo "No canonical migrations found" >&2
  exit 2
fi
echo "Canonical migration plan: ${#migration_files[@]} files in timestamp order (two passes on execution)"
for file in "${migration_files[@]}"; do
  echo "  $(basename "$file")"
done
echo "Functional witnesses: 01..05; benchmark skipped=$SKIP_BENCH; local cold disk only"
if [[ "$EXECUTE" == 0 ]]; then
  echo "PLANNED ONLY: no Docker, network queries, synthetic datasets or report writes"
  exit 0
fi

# Avoid leaving a previous successful report at the location of a failed run.
if [[ -n "$OUT_DIR" ]]; then
  if [[ -e "$OUT_DIR" ]]; then
    echo "Choose a fresh --out-dir (already exists: $OUT_DIR)" >&2
    exit 2
  fi
  mkdir -p "$OUT_DIR"
  OUT_DIR="$(cd "$OUT_DIR" && pwd)"
fi
export BIND_STORAGE_ANCHOR_DATE="$ANCHOR_UTC"
export MIGRATIONS_DIR

cleanup() {
  echo "Cleaning up isolated Docker Compose project ${COMPOSE_PROJECT}..."
  docker compose -p "${COMPOSE_PROJECT}" -f "${COMPOSE_FILE}" down -v --remove-orphans >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== Bind T0.3.8 Storage Spike Runner ==="
echo "Project: ${COMPOSE_PROJECT}"
echo "Machine: $(uname -srm)"
df -h .
docker info --format 'Docker: {{.ServerVersion}} | CPUs={{.NCPU}} | MemBytes={{.MemTotal}}'

echo "Starting pinned ClickHouse 26.3.72.6 with ephemeral ports..."
docker compose -p "${COMPOSE_PROJECT}" -f "${COMPOSE_FILE}" up -d --wait

HTTP_PORT="$(docker compose -p "${COMPOSE_PROJECT}" -f "${COMPOSE_FILE}" port clickhouse 8123 | awk -F: '{print $NF}')"
CH_URL="http://127.0.0.1:${HTTP_PORT}"
echo "ClickHouse HTTP endpoint: ${CH_URL}"

echo "Applying ClickHouse DDL migrations (pass 1)..."
if [[ "$CANONICAL_MIGRATE" == 1 ]]; then
  repo_root="$(cd "${SCRIPT_DIR}/../.." && pwd)"
  canonical_migrate() {
    CLICKHOUSE_URL="$CH_URL" CLICKHOUSE_DATABASE=bind CLICKHOUSE_USER=default CLICKHOUSE_PASSWORD="" \
      make -C "$repo_root" migrate
  }
  migration_history() {
    docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T clickhouse \
      clickhouse-client --database bind --query \
      "SELECT filename, sha256, phase, recorded_at FROM bind_schema_migrations ORDER BY filename, phase FORMAT TSVRaw"
  }
  canonical_migrate
  first_history=$(migration_history)
  test "$(printf '%s\n' "$first_history" | wc -l)" -eq "$((2 * ${#migration_files[@]}))"
  echo "Re-applying via make migrate; verifying history is byte-identical..."
  canonical_migrate
  test "$first_history" = "$(migration_history)"
  echo "Canonical migration history unchanged: ${#migration_files[@]} applied migrations"
else
  COMPOSE_PROJECT="${COMPOSE_PROJECT}" COMPOSE_FILE="${COMPOSE_FILE}" "${SCRIPT_DIR}/apply_migrations.sh"
  echo "Re-applying ClickHouse DDL migrations (pass 2 — idempotency check)..."
  COMPOSE_PROJECT="${COMPOSE_PROJECT}" COMPOSE_FILE="${COMPOSE_FILE}" "${SCRIPT_DIR}/apply_migrations.sh"
fi

run_witness() {
  local script="$1"
  local tag="$2"
  shift 2
  if [[ -n "${OUT_DIR}" ]]; then
    python3 "${SCRIPT_DIR}/${script}" "${CH_URL}" "$@" | tee "${OUT_DIR}/${tag}.log"
  else
    python3 "${SCRIPT_DIR}/${script}" "${CH_URL}" "$@"
  fi
}

run_witness "witness_01_tenant_isolation.py" "witness_01"
run_witness "witness_02_ttl_and_tiering.py" "witness_02"
run_witness "witness_03_text_index.py" "witness_03"
run_witness "witness_04_slot_vs_map_equiv.py" "witness_04" 1000000
run_witness "witness_05_ingest_strategy.py" "witness_05"

if [[ "${SKIP_BENCH}" -eq 0 ]]; then
  echo "Running Go synthetic load & compression benchmark (--raw-gb ${RAW_GB})..."
  BENCH_ARGS+=(--execute --url "$CH_URL")
  if [[ -n "${OUT_DIR}" ]]; then
    BENCH_ARGS+=(--out-json "${OUT_DIR}/bench_${RAW_GB}gb.json")
  fi
  run_bench "${BENCH_ARGS[@]}"
fi

echo "=== Storage Spike Run Complete ==="
