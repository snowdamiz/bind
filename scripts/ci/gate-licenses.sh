#!/usr/bin/env bash
# CI gate: License compliance across native/ Rust crates (cargo-deny),
# JS/TS lockfiles, SPDX source headers, and evaluation corpus hygiene (T0.1.7).

set -euo pipefail

ROOT="."
HAS_RUST_CRATES_ONLY=0
REQUIRE_RUST_CRATES=0
DENY_CONFIG=""
POLICY_PATH=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

usage() {
  cat <<'EOF'
Usage: scripts/ci/gate-licenses.sh [--root DIR] [--deny-config FILE] [--policy FILE] [--has-rust-crates] [--require-rust-crates]

Environment:
  CARGO_DENY_BIN   Explicit path to cargo-deny binary (overrides PATH lookup)
  NODE_BIN         Explicit path to node binary (overrides PATH lookup)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      ROOT="${2:?--root requires a directory argument}"
      shift 2
      ;;
    --deny-config)
      DENY_CONFIG="${2:?--deny-config requires a file argument}"
      shift 2
      ;;
    --policy)
      POLICY_PATH="${2:?--policy requires a file argument}"
      shift 2
      ;;
    --has-rust-crates)
      HAS_RUST_CRATES_ONLY=1
      shift
      ;;
    --require-rust-crates)
      REQUIRE_RUST_CRATES=1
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

if [ ! -d "$ROOT" ]; then
  echo "ERROR: root directory does not exist: $ROOT" >&2
  exit 2
fi

if [ -z "$DENY_CONFIG" ]; then
  if [ -f "$ROOT/deny.toml" ]; then
    DENY_CONFIG="$ROOT/deny.toml"
  elif [ -f "$REPO_ROOT/deny.toml" ]; then
    DENY_CONFIG="$REPO_ROOT/deny.toml"
  else
    echo "FAIL [license-check]: deny.toml not found" >&2
    exit 1
  fi
fi

if [ -z "$POLICY_PATH" ]; then
  if [ -f "$ROOT/scripts/ci/license-policy.json" ]; then
    POLICY_PATH="$ROOT/scripts/ci/license-policy.json"
  elif [ -f "$SCRIPT_DIR/license-policy.json" ]; then
    POLICY_PATH="$SCRIPT_DIR/license-policy.json"
  else
    echo "FAIL [license-check]: license-policy.json not found" >&2
    exit 1
  fi
fi

NATIVE_DIR="$ROOT/native"

if [ "$HAS_RUST_CRATES_ONLY" = "1" ]; then
  if [ ! -d "$NATIVE_DIR" ]; then
    echo "false"
    exit 0
  fi
  if ! found_manifests="$(
    find "$NATIVE_DIR" -mindepth 1 \
      \( -name target -o -name vendor -o -name .git -o -name node_modules \) -prune \
      -o -type f -name 'Cargo.toml' -print
  )"; then
    echo "FAIL [license-check/rust]: failed to scan '$NATIVE_DIR' for Cargo.toml" >&2
    exit 1
  fi
  if [ -n "$found_manifests" ]; then
    echo "true"
  else
    echo "false"
  fi
  exit 0
fi

NODE="${NODE_BIN:-}"
if [ -n "$NODE" ]; then
  if [ ! -x "$NODE" ]; then
    echo "FAIL [license-check/repo]: NODE_BIN is not executable: $NODE" >&2
    exit 1
  fi
else
  if ! NODE="$(command -v node 2>/dev/null)"; then
    echo "FAIL [license-check/repo]: 'node' binary not found in PATH" >&2
    exit 1
  fi
fi

if ! discovered_rust_roots="$("$NODE" "$SCRIPT_DIR/check-licenses.mjs" --list-rust-roots --root "$ROOT")"; then
  echo "FAIL [license-check/rust]: failed to enumerate Cargo workspaces under '$NATIVE_DIR'" >&2
  exit 1
fi

RUST_MANIFESTS=()
while IFS= read -r manifest; do
  if [ -n "$manifest" ]; then
    RUST_MANIFESTS+=("$manifest")
  fi
done <<< "$discovered_rust_roots"

failures=0

# 1. Rust native/ license check via cargo-deny
if [ "${#RUST_MANIFESTS[@]}" -eq 0 ]; then
  if [ "$REQUIRE_RUST_CRATES" = "1" ]; then
    echo "FAIL [license-check]: no Rust manifests found under '$NATIVE_DIR' (--require-rust-crates set)" >&2
    failures=$((failures + 1))
  else
    echo "SKIP [license-check/rust]: no Rust manifests found under '$NATIVE_DIR'"
  fi
else
  resolve_cargo_deny() {
    if [ -n "${CARGO_DENY_BIN:-}" ]; then
      if [ -x "$CARGO_DENY_BIN" ]; then
        printf '%s\n' "$CARGO_DENY_BIN"
        return 0
      fi
      echo "ERROR: CARGO_DENY_BIN is set but not executable: $CARGO_DENY_BIN" >&2
      return 1
    fi
    if command -v cargo-deny >/dev/null 2>&1; then
      command -v cargo-deny
      return 0
    fi
    if [ -x "$HOME/.cargo/bin/cargo-deny" ]; then
      printf '%s\n' "$HOME/.cargo/bin/cargo-deny"
      return 0
    fi
    return 1
  }

  if ! CARGO_DENY="$(resolve_cargo_deny)"; then
    echo "FAIL [license-check/rust]: found ${#RUST_MANIFESTS[@]} Rust manifest(s) under '$NATIVE_DIR', but 'cargo-deny' binary was not found." >&2
    failures=$((failures + 1))
  else
    echo "INFO [license-check/rust]: using cargo-deny at $CARGO_DENY with config $DENY_CONFIG"
    "$CARGO_DENY" --version || true
    for manifest in "${RUST_MANIFESTS[@]}"; do
      echo "INFO [license-check/rust]: checking licenses for $manifest"
      if ! "$CARGO_DENY" --manifest-path "$manifest" --config "$DENY_CONFIG" --locked check licenses; then
        echo "FAIL [license-check/rust]: cargo-deny failed for $manifest" >&2
        failures=$((failures + 1))
      fi
    done
  fi
fi

# 2. JS/TS lockfile, SPDX header, and eval corpus license hygiene check
if ! "$NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$ROOT" --policy "$POLICY_PATH"; then
  failures=$((failures + 1))
fi

if [ "$failures" -gt 0 ]; then
  echo "FAIL [license-check]: $failures license gate check(s) failed" >&2
  exit 1
fi

echo "PASS [license-check]: all license checks passed"
