#!/usr/bin/env bash
# CI gate: mandatory Rust vulnerability audit (`cargo audit`) of the pinned
# Mesh source in vendor/mesh (T0.1.7, D21). Every locked Cargo graph must resolve
# and every lockfile must pass the real scanner.

set -euo pipefail

ROOT="."

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOF'
Usage: scripts/ci/gate-rust-audit.sh [--root DIR]

Environment:
  CARGO_BIN                       Explicit path to cargo binary (overrides PATH/rustup lookup)
  CARGO_AUDIT_BIN                 Explicit path to cargo-audit binary (overrides PATH lookup)
  CARGO_AUDIT_DB                  Optional advisory DB path passed via --db
  CARGO_AUDIT_NO_FETCH            Set to 1 to pass --no-fetch (for offline/pre-fetched DBs)
  CARGO_AUDIT_DENY_LEVEL          Warning class to deny (default: yanked)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      ROOT="${2:?--root requires a directory argument}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! discovered_locks="$(bash "$SCRIPT_DIR/cargo-workspaces.sh" --root "$ROOT" --lockfiles)"; then
  echo "FAIL [rust-cargo-audit]: failed to resolve locked Mesh Cargo graphs" >&2
  exit 1
fi

LOCKFILES=()
while IFS= read -r lockfile; do
  if [ -n "$lockfile" ]; then
    LOCKFILES+=("$lockfile")
  fi
done <<< "$discovered_locks"

if [ "${#LOCKFILES[@]}" -eq 0 ]; then
  echo "FAIL [rust-cargo-audit]: no Mesh Cargo.lock files discovered" >&2
  exit 1
fi

resolve_cargo_audit() {
  if [ -n "${CARGO_AUDIT_BIN:-}" ]; then
    if [ -x "$CARGO_AUDIT_BIN" ]; then
      printf '%s\n' "$CARGO_AUDIT_BIN"
      return 0
    fi
    echo "ERROR: CARGO_AUDIT_BIN is set but not executable: $CARGO_AUDIT_BIN" >&2
    return 1
  fi

  if command -v cargo-audit >/dev/null 2>&1; then
    command -v cargo-audit
    return 0
  fi

  if [ -n "${HOME:-}" ] && [ -x "$HOME/.cargo/bin/cargo-audit" ]; then
    printf '%s\n' "$HOME/.cargo/bin/cargo-audit"
    return 0
  fi

  return 1
}

if ! CARGO_AUDIT="$(resolve_cargo_audit)"; then
  echo "FAIL [rust-cargo-audit]: found ${#LOCKFILES[@]} lockfile(s) under vendor/mesh, but 'cargo-audit' binary was not found." >&2
  echo "  Install cargo-audit or set CARGO_AUDIT_BIN." >&2
  exit 1
fi

echo "INFO [rust-cargo-audit]: using cargo-audit at $CARGO_AUDIT"
"$CARGO_AUDIT" audit --version

DENY_LEVEL="${CARGO_AUDIT_DENY_LEVEL:-yanked}"
audit_extra_args=()
if [ -n "${CARGO_AUDIT_DB:-}" ]; then
  audit_extra_args+=(--db "$CARGO_AUDIT_DB")
fi
if [ "${CARGO_AUDIT_NO_FETCH:-0}" = "1" ]; then
  audit_extra_args+=(--no-fetch)
fi
if [ -n "$DENY_LEVEL" ]; then
  audit_extra_args+=(--deny "$DENY_LEVEL")
fi

failures=0
for lockfile in "${LOCKFILES[@]}"; do
  echo "INFO [rust-cargo-audit]: auditing $lockfile"
  if ! "$CARGO_AUDIT" audit --file "$lockfile" ${audit_extra_args[@]+"${audit_extra_args[@]}"}; then
    echo "FAIL [rust-cargo-audit]: audit failed for $lockfile" >&2
    failures=$((failures + 1))
  fi
done

if [ "$failures" -gt 0 ]; then
  echo "FAIL [rust-cargo-audit]: $failures of ${#LOCKFILES[@]} lockfile(s) failed cargo audit" >&2
  exit 1
fi

echo "PASS [rust-cargo-audit]: ${#LOCKFILES[@]} lockfile(s) under vendor/mesh passed cargo audit"
