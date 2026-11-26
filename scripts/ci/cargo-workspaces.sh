#!/usr/bin/env bash
# Shared authoritative Cargo workspace root discovery for Bind CI gates (T0.1.7).
# Uses `cargo locate-project --workspace` to resolve exact workspace root manifests
# under `native/` without manual TOML/glob parsing.

set -euo pipefail

ROOT="."
MODE="roots"
INCLUDE_LOCKFILES=0

usage() {
  cat <<'EOF'
Usage: scripts/ci/cargo-workspaces.sh [--root DIR] [--roots | --has-crates] [--include-lockfiles]

Environment:
  CARGO_BIN    Explicit path to cargo binary (overrides PATH/rustup lookup)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      ROOT="${2:?--root requires a directory argument}"
      shift 2
      ;;
    --roots)
      MODE="roots"
      shift
      ;;
    --has-crates)
      MODE="has-crates"
      shift
      ;;
    --include-lockfiles)
      INCLUDE_LOCKFILES=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR [cargo-workspaces]: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ ! -d "$ROOT" ]; then
  echo "ERROR [cargo-workspaces]: root directory does not exist: $ROOT" >&2
  exit 2
fi

ROOT_CANON="$(cd -- "$ROOT" && pwd -P)"
NATIVE_DIR="$ROOT_CANON/native"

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

if [ "$MODE" = "has-crates" ]; then
  if [ "${#MANIFESTS[@]}" -gt 0 ]; then
    echo "true"
    exit 0
  fi
  if [ "$INCLUDE_LOCKFILES" = "1" ]; then
    LOCKFILES=()
    while IFS= read -r l; do
      if [ -n "$l" ]; then
        LOCKFILES+=("$l")
      fi
    done < <(discover_lockfiles)
    if [ "${#LOCKFILES[@]}" -gt 0 ]; then
      echo "true"
      exit 0
    fi
  fi
  echo "false"
  exit 0
fi

if [ "${#MANIFESTS[@]}" -eq 0 ]; then
  exit 0
fi

resolve_cargo() {
  if [ -n "${CARGO_BIN:-}" ]; then
    if [ -x "$CARGO_BIN" ]; then
      printf '%s\n' "$CARGO_BIN"
      return 0
    fi
    echo "ERROR [cargo-workspaces]: CARGO_BIN is set but not executable: $CARGO_BIN" >&2
    return 1
  fi

  if command -v cargo >/dev/null 2>&1; then
    command -v cargo
    return 0
  fi

  if [ -n "${HOME:-}" ] && [ -x "$HOME/.cargo/bin/cargo" ]; then
    printf '%s\n' "$HOME/.cargo/bin/cargo"
    return 0
  fi

  if command -v rustup >/dev/null 2>&1; then
    local rustup_cargo
    if rustup_cargo="$(rustup which cargo 2>/dev/null)" && [ -x "$rustup_cargo" ]; then
      printf '%s\n' "$rustup_cargo"
      return 0
    fi
  fi

  return 1
}

if ! CARGO="$(resolve_cargo)"; then
  echo "FAIL [cargo-workspaces]: found ${#MANIFESTS[@]} Cargo.toml manifest(s) under '$NATIVE_DIR', but 'cargo' binary was not found." >&2
  echo "  Install cargo or set CARGO_BIN." >&2
  exit 1
fi

err_file="$(mktemp)"
trap 'rm -f "${err_file:-}"' EXIT

RAW_ROOTS=()
for manifest in "${MANIFESTS[@]}"; do
  if ! ws_root="$("$CARGO" locate-project --workspace --message-format plain --manifest-path "$manifest" 2>"$err_file")"; then
    echo "FAIL [cargo-workspaces]: cargo locate-project --workspace failed for '$manifest':" >&2
    cat "$err_file" >&2
    exit 1
  fi

  if [ -z "$ws_root" ] || [ ! -f "$ws_root" ]; then
    echo "FAIL [cargo-workspaces]: cargo locate-project returned missing manifest '$ws_root' for '$manifest'" >&2
    exit 1
  fi

  ws_dir="$(cd -- "$(dirname "$ws_root")" && pwd -P)"
  ws_canon="$ws_dir/$(basename "$ws_root")"

  case "$ws_canon" in
    "$ROOT_CANON"/*)
      ;;
    *)
      echo "FAIL [cargo-workspaces]: resolved workspace root '$ws_canon' for '$manifest' escapes repository root '$ROOT_CANON'" >&2
      exit 1
      ;;
  esac

  RAW_ROOTS+=("$ws_canon")
done

if [ "${#RAW_ROOTS[@]}" -gt 0 ]; then
  printf '%s\n' "${RAW_ROOTS[@]}" | LC_ALL=C sort -u
fi
