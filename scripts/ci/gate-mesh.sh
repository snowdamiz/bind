#!/usr/bin/env bash
# CI gate: Mesh formatter (`meshc fmt --check`) and linter (`meshc lint`) (T0.1.7).
#
# Works around upstream meshc CLI limitations verified in snowdamiz/mesh-lang
# compiler/meshc/src/main.rs:
#   1. `meshc fmt` and `meshc lint` accept only a single <path> argument.
#   2. Neither supports `--exclude` or ignore files; directory traversal skips
#      only dot-prefixed entries, so scanning `.` descends into `vendor/mesh/`.
#   3. Both exit non-zero (`No .mpl files found`) when a directory has 0 `.mpl` files.

set -euo pipefail

ROOT="."
LIST_FILES=0
REQUIRE_FILES=1

usage() {
  cat <<'EOF'
Usage: scripts/ci/gate-mesh.sh [--root DIR] [--list-files] [--require-files] [--allow-empty]

Environment:
  MESHC_BIN                 Explicit path to meshc binary (overrides PATH lookup)
  GATE_MESH_REQUIRE_FILES   Set to 1 to fail when 0 Bind-owned .mpl files exist (default: 1)
  GATE_MESH_ALLOW_EMPTY     Set to 1 to skip cleanly when 0 Bind-owned .mpl files exist
EOF
}

if [ "${GATE_MESH_ALLOW_EMPTY:-0}" = "1" ]; then
  REQUIRE_FILES=0
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      ROOT="${2:?--root requires a directory argument}"
      shift 2
      ;;
    --list-files)
      LIST_FILES=1
      shift
      ;;
    --require-files)
      REQUIRE_FILES=1
      shift
      ;;
    --allow-empty)
      REQUIRE_FILES=0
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

if [ "${GATE_MESH_REQUIRE_FILES:-0}" = "1" ]; then
  REQUIRE_FILES=1
fi

if [ ! -d "$ROOT" ]; then
  echo "ERROR: root directory does not exist: $ROOT" >&2
  exit 2
fi

discover_mesh_files() (
  cd -- "$ROOT" || exit 1
  find . -mindepth 1 -type d \
    \( -name .git -o -name .mesh -o -name node_modules -o -name .audit -o -name .build \
       -o -path './vendor/mesh' -o -path './target' -o -path './native/*/target' \
       -o -path './build' -o -path './dist' -o -path './web/dist' \) -prune \
    -o -type f -name '*.mpl' -print | LC_ALL=C sort
)

resolve_meshc() {
  if [ -n "${MESHC_BIN:-}" ]; then
    if [ -x "$MESHC_BIN" ]; then
      printf '%s\n' "$MESHC_BIN"
      return 0
    fi
    echo "ERROR: MESHC_BIN is set but not executable: $MESHC_BIN" >&2
    return 1
  fi

  if command -v meshc >/dev/null 2>&1; then
    command -v meshc
    return 0
  fi

  for candidate in \
    "$HOME/.mesh/bin/meshc" \
    "/usr/local/bin/meshc" \
    "$ROOT/vendor/mesh/target/release/meshc"; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  return 1
}

if ! discovered_mesh_files="$(discover_mesh_files)"; then
  echo "FAIL [mesh-fmt-lint]: failed to discover Mesh source files under '$ROOT'" >&2
  exit 1
fi

MESH_FILES=()
while IFS= read -r file; do
  if [ -n "$file" ]; then
    MESH_FILES+=("${ROOT%/}/${file#./}")
  fi
done <<< "$discovered_mesh_files"

if [ "$LIST_FILES" = "1" ]; then
  if [ "${#MESH_FILES[@]}" -gt 0 ]; then
    printf '%s\n' "${MESH_FILES[@]}"
  fi
  exit 0
fi

if [ "${#MESH_FILES[@]}" -eq 0 ]; then
  if [ "$REQUIRE_FILES" = "1" ]; then
    echo "FAIL [mesh-fmt-lint]: no Bind-owned .mpl files found under '$ROOT' (pass --allow-empty to permit 0 files)" >&2
    exit 1
  fi
  echo "SKIP [mesh-fmt-lint]: 0 Bind-owned .mpl files found under '$ROOT'"
  exit 0
fi

if ! MESHC="$(resolve_meshc)"; then
  echo "FAIL [mesh-fmt-lint]: found ${#MESH_FILES[@]} Bind-owned .mpl file(s), but 'meshc' binary was not found." >&2
  echo "  Set MESHC_BIN, add meshc to PATH, or wire the T0.1.3/T0.1.4 toolchain artifact into CI." >&2
  exit 1
fi

echo "INFO [mesh-fmt-lint]: using meshc at $MESHC"
"$MESHC" --version || true
echo "INFO [mesh-fmt-lint]: checking ${#MESH_FILES[@]} Bind-owned .mpl file(s)"

fmt_failures=0
lint_failures=0

for file in "${MESH_FILES[@]}"; do
  if ! "$MESHC" fmt --check "$file"; then
    echo "FAIL [meshc fmt --check]: $file" >&2
    fmt_failures=$((fmt_failures + 1))
  fi
  if ! "$MESHC" lint "$file"; then
    echo "FAIL [meshc lint]: $file" >&2
    lint_failures=$((lint_failures + 1))
  fi
done

if [ "$fmt_failures" -gt 0 ] || [ "$lint_failures" -gt 0 ]; then
  echo "FAIL [mesh-fmt-lint]: fmt_failures=$fmt_failures lint_failures=$lint_failures across ${#MESH_FILES[@]} file(s)" >&2
  exit 1
fi

echo "PASS [mesh-fmt-lint]: ${#MESH_FILES[@]} file(s) passed meshc fmt --check and meshc lint"
