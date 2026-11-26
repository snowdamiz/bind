#!/usr/bin/env bash
# CI gate: Rust vulnerability audit (`cargo audit`) for native packages under `native/` (T0.1.7).
# Enforces section 14 supply-chain rule: every native Rust workspace/standalone crate
# must carry a committed `Cargo.lock` and pass `cargo audit`.

set -euo pipefail

ROOT="."
HAS_CRATES_ONLY=0
REQUIRE_CRATES=0

usage() {
  cat <<'EOF'
Usage: scripts/ci/gate-rust-audit.sh [--root DIR] [--has-crates] [--require-crates]

Environment:
  CARGO_AUDIT_BIN                 Explicit path to cargo-audit binary (overrides PATH lookup)
  CARGO_AUDIT_DB                  Optional advisory DB path passed via --db
  CARGO_AUDIT_NO_FETCH            Set to 1 to pass --no-fetch (for offline/pre-fetched DBs)
  CARGO_AUDIT_DENY_LEVEL          Warning class to deny (default: yanked)
  GATE_RUST_AUDIT_REQUIRE_CRATES  Set to 1 to fail when native/ contains 0 crates
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      ROOT="${2:?--root requires a directory argument}"
      shift 2
      ;;
    --has-crates)
      HAS_CRATES_ONLY=1
      shift
      ;;
    --require-crates)
      REQUIRE_CRATES=1
      shift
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

if [ "${GATE_RUST_AUDIT_REQUIRE_CRATES:-0}" = "1" ]; then
  REQUIRE_CRATES=1
fi

NATIVE_DIR="$ROOT/native"

discover_manifests() {
  if [ ! -d "$NATIVE_DIR" ]; then
    return 0
  fi
  find "$NATIVE_DIR" \
    \( -name target -o -name vendor -o -name .git -o -name node_modules \) -prune \
    -o -type f -name 'Cargo.toml' -print | LC_ALL=C sort
}

discover_lockfiles() {
  if [ ! -d "$NATIVE_DIR" ]; then
    return 0
  fi
  find "$NATIVE_DIR" \
    \( -name target -o -name vendor -o -name .git -o -name node_modules \) -prune \
    -o -type f -name 'Cargo.lock' -print | LC_ALL=C sort
}

MANIFESTS=()
while IFS= read -r m; do
  if [ -n "$m" ]; then
    MANIFESTS+=("$m")
  fi
done < <(discover_manifests)

LOCKFILES=()
while IFS= read -r l; do
  if [ -n "$l" ]; then
    LOCKFILES+=("$l")
  fi
done < <(discover_lockfiles)

if [ "$HAS_CRATES_ONLY" = "1" ]; then
  if [ "${#MANIFESTS[@]}" -gt 0 ] || [ "${#LOCKFILES[@]}" -gt 0 ]; then
    echo "true"
  else
    echo "false"
  fi
  exit 0
fi

if [ "${#MANIFESTS[@]}" -eq 0 ] && [ "${#LOCKFILES[@]}" -eq 0 ]; then
  if [ "$REQUIRE_CRATES" = "1" ]; then
    echo "FAIL [rust-cargo-audit]: no Rust crates found under '$NATIVE_DIR' (--require-crates set)" >&2
    exit 1
  fi
  echo "SKIP [rust-cargo-audit]: no Rust manifests or lockfiles found under '$NATIVE_DIR'"
  exit 0
fi

# Verify committed Cargo.lock coverage for every workspace and crate under native/.
# - A manifest declaring [workspace] must have a Cargo.lock in its own directory.
# - Any other manifest must have a Cargo.lock in its own directory or in an
#   ancestor [workspace] directory within native/.
missing_locks=0
for manifest in "${MANIFESTS[@]}"; do
  dir="$(dirname "$manifest")"
  if grep -qE '^[[:space:]]*\[workspace\]' "$manifest"; then
    if [ ! -f "$dir/Cargo.lock" ]; then
      echo "FAIL [rust-cargo-audit]: workspace '$manifest' is missing committed '$dir/Cargo.lock'" >&2
      missing_locks=$((missing_locks + 1))
    fi
    continue
  fi

  found_lock=0
  check_dir="$dir"
  while :; do
    if [ -f "$check_dir/Cargo.lock" ]; then
      found_lock=1
      break
    fi
    if [ "$check_dir" = "$NATIVE_DIR" ] || [ "$check_dir" = "/" ] || [ "$check_dir" = "." ]; then
      break
    fi
    parent="$(dirname "$check_dir")"
    if [ "$parent" = "$check_dir" ]; then
      break
    fi
    if [ -f "$parent/Cargo.toml" ] && grep -qE '^[[:space:]]*\[workspace\]' "$parent/Cargo.toml" && [ -f "$parent/Cargo.lock" ]; then
      found_lock=1
      break
    fi
    check_dir="$parent"
  done
  if [ "$found_lock" = "0" ]; then
    echo "FAIL [rust-cargo-audit]: crate '$manifest' has no committed Cargo.lock (required by section 14 supply-chain policy)" >&2
    missing_locks=$((missing_locks + 1))
  fi
done

if [ "$missing_locks" -gt 0 ]; then
  exit 1
fi

if [ "${#LOCKFILES[@]}" -eq 0 ]; then
  echo "FAIL [rust-cargo-audit]: Rust manifests found under '$NATIVE_DIR' but 0 Cargo.lock files discovered" >&2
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

  if [ -x "$HOME/.cargo/bin/cargo-audit" ]; then
    printf '%s\n' "$HOME/.cargo/bin/cargo-audit"
    return 0
  fi

  return 1
}

if ! CARGO_AUDIT="$(resolve_cargo_audit)"; then
  echo "FAIL [rust-cargo-audit]: found ${#LOCKFILES[@]} lockfile(s) under '$NATIVE_DIR', but 'cargo-audit' binary was not found." >&2
  echo "  Install cargo-audit or set CARGO_AUDIT_BIN." >&2
  exit 1
fi

echo "INFO [rust-cargo-audit]: using cargo-audit at $CARGO_AUDIT"
"$CARGO_AUDIT" audit --version 2>/dev/null || "$CARGO_AUDIT" --version || true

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

echo "PASS [rust-cargo-audit]: ${#LOCKFILES[@]} lockfile(s) under '$NATIVE_DIR' passed cargo audit"
