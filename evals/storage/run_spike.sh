#!/usr/bin/env bash
set -euo pipefail

# Reproducible runner for T0.3.8 (Bind Storage Spike) on pinned ClickHouse 26.3.72.6 LTS.
# Uses an isolated Docker Compose project name and ephemeral localhost ports.
#
# Examples:
#   # Full 100 GB T0.3.8 run (requires sufficient host disk & Docker RAM; disk guard checks first):
#   ./evals/storage/run_spike.sh --raw-gb 100 --out-dir /tmp/bind-storage-100gb
#
#   # Scaled local verification run (clearly labeled as SCALED_LOCAL_RUN, never presented as full):
#   ./evals/storage/run_spike.sh --raw-gb 5 --out-dir /tmp/bind-storage-5gb
#
#   # Witness functional suite only (tenant isolation, TTL/tiering, TEXT index, slot vs map, ingest):
#   ./evals/storage/run_spike.sh --skip-bench

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
COMPOSE_PROJECT="bind-storage-spike-$$"

RAW_GB="100"
WORKERS="4"
BATCH_ROWS="100000"
MAP_MAX_GB="1.0"
MIN_FREE_GB="25.0"
SKIP_BENCH="0"
ALLOW_LOW_DISK="0"
OUT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --raw-gb) RAW_GB="$2"; shift 2 ;;
    --workers) WORKERS="$2"; shift 2 ;;
    --batch-rows) BATCH_ROWS="$2"; shift 2 ;;
    --map-max-gb) MAP_MAX_GB="$2"; shift 2 ;;
    --min-free-gb) MIN_FREE_GB="$2"; shift 2 ;;
    --skip-bench) SKIP_BENCH="1"; shift ;;
    --allow-low-disk) ALLOW_LOW_DISK="1"; shift ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '3,16p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -n "${OUT_DIR}" ]]; then
  mkdir -p "${OUT_DIR}"
fi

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
COMPOSE_PROJECT="${COMPOSE_PROJECT}" COMPOSE_FILE="${COMPOSE_FILE}" "${SCRIPT_DIR}/apply_migrations.sh"
echo "Re-applying ClickHouse DDL migrations (pass 2 — idempotency check)..."
COMPOSE_PROJECT="${COMPOSE_PROJECT}" COMPOSE_FILE="${COMPOSE_FILE}" "${SCRIPT_DIR}/apply_migrations.sh"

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
  BENCH_ARGS=(
    --url "${CH_URL}"
    --raw-gb "${RAW_GB}"
    --workers "${WORKERS}"
    --batch-rows "${BATCH_ROWS}"
    --map-max-gb "${MAP_MAX_GB}"
    --min-free-gb "${MIN_FREE_GB}"
  )
  if [[ "${ALLOW_LOW_DISK}" -eq 1 ]]; then
    BENCH_ARGS+=(--allow-low-disk)
  fi
  if [[ -n "${OUT_DIR}" ]]; then
    BENCH_ARGS+=(--out-json "${OUT_DIR}/bench_${RAW_GB}gb.json")
  fi
  (cd "${SCRIPT_DIR}/bench" && go run . "${BENCH_ARGS[@]}")
fi

echo "=== Storage Spike Run Complete ==="
