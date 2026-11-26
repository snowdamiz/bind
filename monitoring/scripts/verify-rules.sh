#!/usr/bin/env bash
set -euo pipefail

# Verify Bind Prometheus alert rules and unit tests with real promtool.
# Uses a local `promtool` binary if present on PATH (unless PROMTOOL_USE_DOCKER=1),
# otherwise runs inside a disposable pinned Prometheus container.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MONITORING_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PROMETHEUS_IMAGE="${PROMETHEUS_IMAGE:-prom/prometheus@sha256:6927e0919a144aa7616fd0137d4816816d42f6b816de3af269ab065250859a62}"

RULE_FILES=(
  "prometheus/rules/loader.yml"
)

TEST_FILES=(
  "prometheus/tests/loader_unclaimed_segment_age.test.yml"
)

run_promtool() {
  if [[ "${PROMTOOL_USE_DOCKER:-0}" != "1" ]] && command -v promtool >/dev/null 2>&1; then
    (cd "${MONITORING_DIR}" && promtool "$@")
  elif command -v docker >/dev/null 2>&1; then
    docker run --rm \
      -v "${MONITORING_DIR}:/monitoring:ro" \
      -w /monitoring \
      --entrypoint promtool \
      "${PROMETHEUS_IMAGE}" \
      "$@"
  else
    echo "error: neither local promtool nor docker is available on PATH" >&2
    exit 1
  fi
}

echo "==> promtool version"
run_promtool --version

echo "==> promtool check rules"
run_promtool check rules --lint=all "${RULE_FILES[@]}"

echo "==> promtool test rules"
run_promtool test rules "${TEST_FILES[@]}"
