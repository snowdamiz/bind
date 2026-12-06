#!/usr/bin/env bash
# Pass/fail verification harness for Bind CI gates (T0.1.7).
# Exercises every gate in an isolated temp workspace with BOTH passing and
# deliberately failing cases — including seeded secrets (T0.1.7 explicit check),
# real gitleaks, real npm lockfile validation, and real locked Cargo resolution.
# Rust audit/license and Mesh CLI spies test gate wiring; the separate CI jobs
# run the pinned real scanners and verified compiler against actual source.
# All synthetic secrets are assembled dynamically at runtime so this script
# itself never contains a literal secret pattern.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0

run_expect_pass() {
  local name="$1"
  shift
  local out
  if out="$("$@" 2>&1)"; then
    echo "PASS: $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "FAIL (expected PASS, got non-zero): $name" >&2
    printf '%s\n' "$out" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

run_expect_fail() {
  local name="$1"
  shift
  local out
  if out="$("$@" 2>&1)"; then
    echo "FAIL (expected FAIL, got exit 0): $name" >&2
    printf '%s\n' "$out" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    echo "PASS (failed as expected): $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  fi
}

run_expect_secret_fail_redacted() {
  local name="$1"
  local raw_secret="$2"
  local expected_rule="$3"
  shift 3
  local report_file="$TMP_DIR/report-${PASS_COUNT}-${FAIL_COUNT}.json"
  local out
  if out="$("$@" --report-path "$report_file" 2>&1)"; then
    echo "FAIL (expected FAIL, got exit 0): $name" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  elif printf '%s\n' "$out" | grep -qF "$raw_secret" || { [ -f "$report_file" ] && grep -qF "$raw_secret" "$report_file"; }; then
    echo "FAIL (secret leaked unredacted in output or report): $name" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  elif [ -n "$expected_rule" ] && ! { [ -f "$report_file" ] && grep -qF "\"RuleID\": \"$expected_rule\"" "$report_file"; }; then
    echo "FAIL (expected rule '$expected_rule' not matched in report): $name" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    echo "PASS (failed as expected, redacted, rule=$expected_rule): $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  fi
}

resolve_real_cargo() {
  if [ -n "${CARGO_BIN:-}" ] && [ -x "$CARGO_BIN" ]; then
    printf '%s\n' "$CARGO_BIN"
    return 0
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
    rustup which cargo
    return 0
  fi
  return 1
}

REAL_CARGO="$(resolve_real_cargo)"
export CARGO_BIN="$REAL_CARGO"
REAL_GITLEAKS="$(command -v gitleaks)"
REAL_NODE="$(command -v node)"
REAL_NPM="$(command -v npm)"

create_minimal_crate() {
  local crate_dir="$1"
  local crate_name="$2"
  local license_line="${3:-}"
  mkdir -p "$crate_dir/src"
  {
    printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\n' "$crate_name"
    if [ -n "$license_line" ]; then
      printf 'license = "%s"\n' "$license_line"
    fi
  } > "$crate_dir/Cargo.toml"
  printf 'pub fn stub() {}\n' > "$crate_dir/src/lib.rs"
}

# ---------------------------------------------------------------------------
# 1. Secret scanning gate (real gitleaks binary)
# ---------------------------------------------------------------------------
echo "=== Verifying secret-scan gate ==="

# The production secret-scan job checks the real repository separately.
# These deterministic controls do not read the developer checkout or credentials.
# Seeded working-tree secrets (assembled at runtime so no literal secret is committed)
SECRET_CLEAN="$TMP_DIR/secret-clean"
mkdir -p "$SECRET_CLEAN"
printf 'hello = "world"\n' > "$SECRET_CLEAN/config.toml"
run_expect_pass "secrets: clean temp directory passes" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_CLEAN" --config "$REPO_ROOT/.gitleaks.toml"

# 1a. Seeded GitHub PAT (built-in gitleaks rule) + verify redaction in logs
SECRET_GH="$TMP_DIR/secret-gh"
mkdir -p "$SECRET_GH"
GH_PREFIX="ghp_"
GH_BODY="A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"
GH_FULL="${GH_PREFIX}${GH_BODY}"
printf 'token = "%s"\n' "$GH_FULL" > "$SECRET_GH/leaked.env"
run_expect_secret_fail_redacted \
  "secrets: seeded GitHub PAT fails build" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GH" --config "$REPO_ROOT/.gitleaks.toml"

# 1b. Seeded OpenRouter API key (bare token proving custom .gitleaks.toml rule, no KEY= prefix)
SECRET_OR="$TMP_DIR/secret-or"
mkdir -p "$SECRET_OR"
OR_PREFIX="sk-or-v1-"
OR_HEX="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
OR_FULL="${OR_PREFIX}${OR_HEX}"
printf '%s\n' "$OR_FULL" > "$SECRET_OR/leaked.txt"
run_expect_secret_fail_redacted \
  "secrets: bare OpenRouter API key fails custom rule" "$OR_FULL" "openrouter-api-key" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_OR" --config "$REPO_ROOT/.gitleaks.toml"

# 1c. Seeded Bind ingest/API keys (bare tokens proving custom .gitleaks.toml rules, no KEY= prefix)
SECRET_BIND="$TMP_DIR/secret-bind"
mkdir -p "$SECRET_BIND"
BIND_PREFIX="bind_live_"
BIND_BODY="9xKmP4qR7sT2vW5yZ8aB1cD3eF6gH0jL"
BIND_FULL="${BIND_PREFIX}${BIND_BODY}"
printf '%s\n' "$BIND_FULL" > "$SECRET_BIND/leaked.txt"
run_expect_secret_fail_redacted \
  "secrets: bare bind_live_ key fails custom rule" "$BIND_FULL" "bind-ingest-or-api-key" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_BIND" --config "$REPO_ROOT/.gitleaks.toml"

for bind_prefix in bpk_ bsk_ bpat_ bprj_; do
  bind_key_fixture="$TMP_DIR/secret-$bind_prefix"
  mkdir -p "$bind_key_fixture"
  bind_token="${bind_prefix}AbCd0123_9xKmP4qR7sT2vW5yZ8aB1cD3eF6gH0jL3m1N5o7P9qR"
  printf '%s\n' "$bind_token" > "$bind_key_fixture/leaked.txt"
  run_expect_secret_fail_redacted \
    "secrets: bare ${bind_prefix} token fails custom rule" "$bind_token" "bind-current-ingest-key" \
    "$SCRIPT_DIR/gate-secrets.sh" --root "$bind_key_fixture" --config "$REPO_ROOT/.gitleaks.toml"
done

# 1c2. Zero-padded 43-char base62 bpk_/bsk_ tokens matching lib/projects/ingest_key_material.mpl
for padded_prefix in bpk_ bsk_; do
  padded_fixture="$TMP_DIR/secret-padded-$padded_prefix"
  mkdir -p "$padded_fixture"
  padded_token="${padded_prefix}00AbCd12_00000000000000000000000000000000000000aBc12"
  printf '%s\n' "$padded_token" > "$padded_fixture/leaked.txt"
  run_expect_secret_fail_redacted \
    "secrets: zero-padded 43-char ${padded_prefix} token matches ingest_key_material contract" \
    "$padded_token" "bind-current-ingest-key" \
    "$SCRIPT_DIR/gate-secrets.sh" --root "$padded_fixture" --config "$REPO_ROOT/.gitleaks.toml"
done

# 1d. Seeded secret committed in git history (removed in HEAD, still caught by --git and base..head)
SECRET_GIT="$TMP_DIR/secret-git"
mkdir -p "$SECRET_GIT"
git -C "$SECRET_GIT" init -q
git -C "$SECRET_GIT" config user.email "ci-verify@bind.local"
git -C "$SECRET_GIT" config user.name "Bind CI Verify"
printf 'token = "initial"\n' > "$SECRET_GIT/app.env"
git -C "$SECRET_GIT" add app.env
git -C "$SECRET_GIT" commit -q -m "initial clean commit"
BASE_COMMIT="$(git -C "$SECRET_GIT" rev-parse HEAD)"
printf 'token = "%s"\n' "$GH_FULL" > "$SECRET_GIT/app.env"
git -C "$SECRET_GIT" add app.env
git -C "$SECRET_GIT" commit -q -m "seed secret"
LEAK_COMMIT="$(git -C "$SECRET_GIT" rev-parse HEAD)"
printf 'token = "placeholder"\n' > "$SECRET_GIT/app.env"
git -C "$SECRET_GIT" add app.env
git -C "$SECRET_GIT" commit -q -m "remove secret from HEAD"
HEAD_COMMIT="$(git -C "$SECRET_GIT" rev-parse HEAD)"
BLOB_OID="$(git -C "$SECRET_GIT" rev-parse HEAD:app.env)"

run_expect_pass "secrets: working tree clean after removal" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml"
run_expect_secret_fail_redacted "secrets: seeded secret in git history still fails --git scan" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --git
run_expect_secret_fail_redacted "secrets: seeded secret in base..head range fails scan" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --log-opts "${BASE_COMMIT}..${HEAD_COMMIT}"
run_expect_pass "secrets: clean base..head range passes scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --log-opts "${LEAK_COMMIT}..${HEAD_COMMIT}"

# 1d2. Real multiple-space --log-opts invocations must normalize identically to preflight
run_expect_secret_fail_redacted "secrets: multiple-space --log-opts with seeded secret still catches leak" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "  ${BASE_COMMIT}..${HEAD_COMMIT}  "
run_expect_secret_fail_redacted "secrets: multiple-space '-n  2   HEAD' catches secret in recent history" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "-n  2   ${HEAD_COMMIT}"
run_expect_pass "secrets: multiple-space clean range passes scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "  ${LEAK_COMMIT}..${HEAD_COMMIT}  "
run_expect_pass "secrets: multiple-space '-n  1   HEAD' on clean tip passes scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "-n  1   ${HEAD_COMMIT}"

# 1d3. Secret introduced ONLY in a git merge-commit resolution (removed in HEAD) must be caught
SECRET_MERGE="$TMP_DIR/secret-merge"
mkdir -p "$SECRET_MERGE"
git -C "$SECRET_MERGE" init -q -b main
git -C "$SECRET_MERGE" config user.email "ci-verify@bind.local"
git -C "$SECRET_MERGE" config user.name "Bind CI Verify"
printf 'token = "base"\n' > "$SECRET_MERGE/app.env"
git -C "$SECRET_MERGE" add app.env
git -C "$SECRET_MERGE" commit -q -m "base"
MERGE_BASE="$(git -C "$SECRET_MERGE" rev-parse HEAD)"
git -C "$SECRET_MERGE" checkout -q -b feature
printf 'token = "feature"\n' > "$SECRET_MERGE/app.env"
git -C "$SECRET_MERGE" add app.env
git -C "$SECRET_MERGE" commit -q -m "feature change"
git -C "$SECRET_MERGE" checkout -q main
printf 'token = "main"\n' > "$SECRET_MERGE/app.env"
git -C "$SECRET_MERGE" add app.env
git -C "$SECRET_MERGE" commit -q -m "main change"
git -C "$SECRET_MERGE" merge --no-commit feature >/dev/null 2>&1 || true
printf 'token = "%s"\n' "$GH_FULL" > "$SECRET_MERGE/app.env"
git -C "$SECRET_MERGE" add app.env
git -C "$SECRET_MERGE" commit -q -m "merge feature introducing secret in resolution"
MERGE_COMMIT="$(git -C "$SECRET_MERGE" rev-parse HEAD)"
printf 'token = "cleaned"\n' > "$SECRET_MERGE/app.env"
git -C "$SECRET_MERGE" add app.env
git -C "$SECRET_MERGE" commit -q -m "remove secret after merge"
MERGE_HEAD="$(git -C "$SECRET_MERGE" rev-parse HEAD)"

run_expect_pass "secrets: merge-history fixture working tree clean after removal" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_MERGE" --config "$REPO_ROOT/.gitleaks.toml"
run_expect_secret_fail_redacted \
  "secrets: merge-commit secret caught by --git with redaction" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_MERGE" --config "$REPO_ROOT/.gitleaks.toml" --git
run_expect_secret_fail_redacted \
  "secrets: merge-commit secret caught by base..head range with redaction" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_MERGE" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "${MERGE_BASE}..${MERGE_HEAD}"
run_expect_secret_fail_redacted \
  "secrets: merge-commit secret caught by multiple-space base..head with redaction" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_MERGE" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "  ${MERGE_BASE}..${MERGE_HEAD}  "
run_expect_secret_fail_redacted \
  "secrets: merge-commit secret caught with explicit -m base..head and redaction" "$GH_FULL" "github-pat" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_MERGE" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "-m ${MERGE_BASE}..${MERGE_HEAD}"
run_expect_pass "secrets: clean post-merge range passes scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_MERGE" --config "$REPO_ROOT/.gitleaks.toml" \
  --log-opts "${MERGE_COMMIT}..${MERGE_HEAD}"

# 1e. Malformed git revision ranges and invalid/unsafe --log-opts must fail closed (gitleaks 8.30.1 regression)
for bad_range in \
  "deadbeef..HEAD" \
  "HEAD..deadbeef" \
  "..HEAD" \
  "HEAD.." \
  "HEAD..HEAD..HEAD" \
  "${BLOB_OID}..HEAD" \
  "nonexistent-ref" \
  "--bogus-flag" \
  "   " \
  "--pretty=oneline HEAD" \
  "-s HEAD" \
  "-n 0 HEAD" \
  "--merges HEAD" \
  "--merges" \
  "--no-merges HEAD" \
  "-m"; do
  run_expect_fail "secrets: malformed --log-opts '$bad_range' fails closed" \
    "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --log-opts "$bad_range"
done

# 1e2. Prove real Gitleaks 8.30.1 ERR [git] output (exit 0) is caught fail-closed under NO_COLOR=1
MOCK_BIN="$TMP_DIR/mock-bin"
mkdir -p "$MOCK_BIN"
cat > "$MOCK_BIN/gitleaks-force-git-err" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "git" ]; then
  shift
  rewritten=()
  while [ \$# -gt 0 ]; do
    if [ "\$1" = "--log-opts" ]; then
      rewritten+=(--log-opts "deadbeef..HEAD")
      shift 2
    else
      rewritten+=("\$1")
      shift
    fi
  done
  exec "$REAL_GITLEAKS" git "\${rewritten[@]}"
fi
exec "$REAL_GITLEAKS" "\$@"
EOF
chmod +x "$MOCK_BIN/gitleaks-force-git-err"
run_expect_fail "secrets: real gitleaks 8.30.1 ERR [git] exit-0 output fails closed with NO_COLOR=1" \
  env GITLEAKS_BIN="$MOCK_BIN/gitleaks-force-git-err" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --log-opts "${LEAK_COMMIT}..${HEAD_COMMIT}"

# 1f. Upstream vendor/mesh/ allowlist prevents false positives on submodule fixtures
SECRET_VENDOR="$TMP_DIR/secret-vendor"
mkdir -p "$SECRET_VENDOR/vendor/mesh/tests"
printf 'fixture = "%s"\n' "$GH_FULL" > "$SECRET_VENDOR/vendor/mesh/tests/fixture.txt"
run_expect_pass "secrets: upstream vendor/mesh/ path excluded per .gitleaks.toml" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_VENDOR" --config "$REPO_ROOT/.gitleaks.toml"

# ---------------------------------------------------------------------------
# 2. Mesh fmt and lint gate (upstream-faithful meshc CLI contract harness)
# ---------------------------------------------------------------------------
echo "=== Verifying mesh-fmt-lint gate ==="

EMPTY_REPO="$TMP_DIR/empty"
mkdir -p "$EMPTY_REPO"
run_expect_fail "mesh: repo without Mesh files fails closed by default" \
  "$SCRIPT_DIR/gate-mesh.sh" --root "$EMPTY_REPO"
run_expect_pass "mesh: repo without Mesh files skips cleanly with --allow-empty" \
  "$SCRIPT_DIR/gate-mesh.sh" --root "$EMPTY_REPO" --allow-empty

# Real repo discovery must find Bind-owned .mpl sources
if [ "$(bash "$SCRIPT_DIR/gate-mesh.sh" --root "$REPO_ROOT" --list-files | wc -l | tr -d ' ')" -gt 0 ]; then
  echo "PASS: mesh: real repo discovery finds Bind-owned .mpl files"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  echo "FAIL: mesh: real repo discovery returned 0 Bind-owned .mpl files" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Mock meshc matching snowdamiz/mesh-lang compiler/meshc/src/main.rs CLI contract:
#   - `meshc --version`
#   - `meshc fmt --check <file>` fails with X0201 if file contains UNFORMATTED
#   - `meshc lint <file>` fails with L0004 if file contains `== true`
cat > "$MOCK_BIN/meshc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --version)
    echo "meshc 0.1.8-mock (contract test)"
    exit 0
    ;;
  fmt)
    if [ "${2:-}" != "--check" ] || [ -z "${3:-}" ]; then
      echo "Usage: meshc fmt --check <path>" >&2
      exit 2
    fi
    target="$3"
    if grep -q 'UNFORMATTED' "$target"; then
      echo "[X0201] Error: File would be reformatted ($target)" >&2
      exit 1
    fi
    exit 0
    ;;
  lint)
    if [ -z "${2:-}" ]; then
      echo "Usage: meshc lint <path>" >&2
      exit 2
    fi
    target="$2"
    if grep -q '== true' "$target"; then
      echo "[L0004] Warning: comparison with the Bool literal \`true\` ($target)" >&2
      exit 1
    fi
    exit 0
    ;;
  *)
    echo "unexpected meshc args: $*" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$MOCK_BIN/meshc"

# 2a. Only vendor/mesh/*.mpl exists -> excluded (0 Bind-owned files -> fails closed unless --allow-empty)
MESH_VENDOR_ONLY="$TMP_DIR/mesh-vendor-only"
mkdir -p "$MESH_VENDOR_ONLY/vendor/mesh/tests"
printf 'UNFORMATTED if x == true do end\n' > "$MESH_VENDOR_ONLY/vendor/mesh/tests/bad.mpl"
run_expect_fail "mesh: vendor/mesh/*.mpl alone fails closed (0 Bind-owned files)" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_VENDOR_ONLY"
run_expect_pass "mesh: vendor/mesh/*.mpl is excluded with --allow-empty" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_VENDOR_ONLY" --allow-empty

# 2a2. vendor/mesh/*.mpl bad + Bind-owned clean .mpl -> passes (excludes vendor/mesh)
mkdir -p "$MESH_VENDOR_ONLY/services/app"
printf 'fn main() do\n  0\nend\n' > "$MESH_VENDOR_ONLY/services/app/main.mpl"
run_expect_pass "mesh: vendor/mesh/*.mpl excluded while Bind-owned .mpl passes" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_VENDOR_ONLY"

# 2a3. Root directory named 'build' is not pruned by -name build
MESH_BUILD_ROOT="$TMP_DIR/build"
mkdir -p "$MESH_BUILD_ROOT/services/app"
printf 'fn main() do\n  0\nend\n' > "$MESH_BUILD_ROOT/services/app/main.mpl"
run_expect_pass "mesh: root directory named 'build' still discovers Bind .mpl files" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_BUILD_ROOT"

mkdir -p "$MESH_BUILD_ROOT/services/app/vendor" "$MESH_BUILD_ROOT/services/app/dist"
for source_dir in vendor dist; do
  source_file="$MESH_BUILD_ROOT/services/app/$source_dir/bad.mpl"
  printf 'UNFORMATTED\n' > "$source_file"
  run_expect_fail "mesh: an ordinary nested '$source_dir' source is checked" \
    env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_BUILD_ROOT"
  printf 'fn main() do\n  0\nend\n' > "$source_file"
done

# 2b. Bind-owned .mpl exists but meshc missing -> fail closed
MESH_NO_BIN="$TMP_DIR/mesh-no-bin"
mkdir -p "$MESH_NO_BIN/services/gateway"
printf 'fn main() do\n  0\nend\n' > "$MESH_NO_BIN/services/gateway/main.mpl"
run_expect_fail "mesh: Bind .mpl files with missing meshc fails closed" \
  env PATH="/usr/bin:/bin" MESHC_BIN="" HOME="$TMP_DIR/empty-home" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_NO_BIN"

# 2c. Clean Bind .mpl file -> pass
run_expect_pass "mesh: clean Bind .mpl file passes fmt and lint" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_NO_BIN"

# 2d. Unformatted Bind .mpl file -> fail
MESH_BAD_FMT="$TMP_DIR/mesh-bad-fmt"
mkdir -p "$MESH_BAD_FMT/lib/record"
printf 'fn add(a,b) do a+b end # UNFORMATTED\n' > "$MESH_BAD_FMT/lib/record/raw.mpl"
run_expect_fail "mesh: unformatted Bind .mpl file fails gate" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_BAD_FMT"

# 2e. Lint-failing Bind .mpl file -> fail
MESH_BAD_LINT="$TMP_DIR/mesh-bad-lint"
mkdir -p "$MESH_BAD_LINT/services/api"
printf 'fn ok(ready :: Bool) -> Bool do\n  if ready == true do true else false end\nend\n' > "$MESH_BAD_LINT/services/api/check.mpl"
run_expect_fail "mesh: lint-failing Bind .mpl file fails gate" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_BAD_LINT"

# ---------------------------------------------------------------------------
# 3. Mesh Rust cargo audit gate (real locked Cargo resolution, scanner spy)
# ---------------------------------------------------------------------------
echo "=== Verifying rust-cargo-audit gate ==="

# All Cargo fixture graphs use local path dependencies only, so lock generation
# and resolution are offline and never build code or download dependencies.
export CARGO_NET_OFFLINE=true
fixture_lock() {
  (cd -- "$1" && "$REAL_CARGO" generate-lockfile --offline >/dev/null)
}

AUDIT_TRACE="$TMP_DIR/audit-trace"
DENY_TRACE="$TMP_DIR/deny-trace"
export AUDIT_TRACE DENY_TRACE REAL_CARGO

cat > "$MOCK_BIN/cargo-audit" <<'AUDIT'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = audit ] && [ "${2:-}" = --version ]; then
  echo "cargo-audit 0.23.0-mock"
  exit 0
fi
[ "${1:-}" = audit ] || exit 2
shift
lockfile=""
while [ $# -gt 0 ]; do
  case "$1" in
    --file) lockfile="$2"; shift 2 ;;
    --deny|--db) shift 2 ;;
    --no-fetch) shift ;;
    *) exit 2 ;;
  esac
done
[ -f "$lockfile" ] || exit 2
printf '%s\n' "$lockfile" >> "$AUDIT_TRACE"
# A deterministic sentinel in a real resolved fixture lock; no claim that the
# mock queried RustSec or reproduced a real advisory.
if grep -q 'name = "vulnerable-crate"' "$lockfile"; then
  echo "mock rejected fixture crate" >&2
  exit 1
fi
AUDIT
chmod +x "$MOCK_BIN/cargo-audit"
export CARGO_AUDIT_BIN="$MOCK_BIN/cargo-audit"

run_expect_fail "rust-audit: missing Mesh checkout fails closed" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$EMPTY_REPO"
mkdir -p "$EMPTY_REPO/vendor/mesh"
run_expect_fail "rust-audit: empty Mesh checkout fails closed" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$EMPTY_REPO"

RUST_NO_LOCK="$TMP_DIR/rust-no-lock"
create_minimal_crate "$RUST_NO_LOCK/vendor/mesh" "mesh-root" MIT
run_expect_fail "rust-audit: Mesh root without lock fails closed" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_NO_LOCK"

RUST_CLEAN="$TMP_DIR/rust-clean"
create_minimal_crate "$RUST_CLEAN/vendor/mesh" "mesh-root" MIT
fixture_lock "$RUST_CLEAN/vendor/mesh"
run_expect_fail "rust-audit: missing cargo-audit binary fails closed" \
  env CARGO_AUDIT_BIN="$TMP_DIR/nonexistent-audit" "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_CLEAN"
run_expect_fail "rust-audit: missing cargo binary fails closed" \
  env CARGO_BIN="$TMP_DIR/nonexistent-cargo" "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_CLEAN"
run_expect_pass "rust-audit: clean locked Mesh root passes mock audit" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_CLEAN"

# Mirror the five lock roots and excluded vendored path dependencies in Mesh
# f8050490. A transitive vendored package must be covered even with no own lock.
RUST_WS="$TMP_DIR/rust-ws"
MESH_FIXTURE="$RUST_WS/vendor/mesh"
create_minimal_crate "$MESH_FIXTURE/compiler/app" app MIT
create_minimal_crate "$MESH_FIXTURE/compiler/helper" helper MIT
create_minimal_crate "$MESH_FIXTURE/third_party/vendored" vendored MIT
create_minimal_crate "$MESH_FIXTURE/third_party/transitive" transitive MIT
cat > "$MESH_FIXTURE/Cargo.toml" <<'TOML'
[workspace]
resolver = "2"
members = ["compiler/app"]
exclude = ["third_party/vendored", "third_party/transitive", "registry"]
TOML
cat >> "$MESH_FIXTURE/compiler/app/Cargo.toml" <<'TOML'
[dependencies]
helper = { path = "../helper" }
vendored = { path = "../../third_party/vendored" }
TOML
cat >> "$MESH_FIXTURE/third_party/vendored/Cargo.toml" <<'TOML'
[dependencies]
transitive = { path = "../transitive" }
TOML
fixture_lock "$MESH_FIXTURE"
for spec in 'fuzz:mesh-fuzz' 'registry:mesh-registry' 'tools/durable-jobs-bench/rust:jobs-bench' 'tools/performance/rust:perf-bench'; do
  graph_dir="$MESH_FIXTURE/${spec%%:*}"
  create_minimal_crate "$graph_dir" "${spec#*:}" MIT
  printf '\n[workspace]\n' >> "$graph_dir/Cargo.toml"
  fixture_lock "$graph_dir"
done
EXPECTED_LOCKS="$TMP_DIR/expected-locks"
printf '%s\n' "$MESH_FIXTURE"/{Cargo.lock,fuzz/Cargo.lock,registry/Cargo.lock,tools/durable-jobs-bench/rust/Cargo.lock,tools/performance/rust/Cargo.lock} > "$EXPECTED_LOCKS"
EXPECTED_MANIFESTS="$TMP_DIR/expected-manifests"
sed 's@/Cargo.lock$@/Cargo.toml@' "$EXPECTED_LOCKS" > "$EXPECTED_MANIFESTS"

: > "$AUDIT_TRACE"
run_expect_pass "rust-audit: all five lock graphs resolve (including lockless vendored paths)" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_WS"
run_expect_pass "rust-audit: exactly the five expected locks reach the scanner" \
  cmp "$EXPECTED_LOCKS" "$AUDIT_TRACE"
run_expect_pass "rust-audit: root and vendored dependencies remain without extra locks" \
  test ! -e "$MESH_FIXTURE/third_party/vendored/Cargo.lock"

# A correctly resolved lock hits the mock scanner's failure path, not an
# earlier discovery error. All independent roots must still be scanned.
RUST_VULN="$TMP_DIR/rust-vuln"
cp -R "$RUST_WS" "$RUST_VULN"
VULN_MESH="$RUST_VULN/vendor/mesh"
sed -i.bak 's/name = "transitive"/name = "vulnerable-crate"/' "$VULN_MESH/third_party/transitive/Cargo.toml"
sed -i.bak 's/transitive = { path =/transitive = { package = "vulnerable-crate", path =/' "$VULN_MESH/third_party/vendored/Cargo.toml"
fixture_lock "$VULN_MESH"
: > "$AUDIT_TRACE"
run_expect_fail "rust-audit: scanner rejection of a resolved fixture lock fails gate" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_VULN"
run_expect_pass "rust-audit: rejected lock still reaches scanner alongside every other graph" \
  test "$(wc -l < "$AUDIT_TRACE")" -eq 5

RUST_WS_EXCLUDED_NOLOCK="$TMP_DIR/rust-ws-excluded-nolock"
cp -R "$RUST_WS" "$RUST_WS_EXCLUDED_NOLOCK"
EXCLUDED_MESH="$RUST_WS_EXCLUDED_NOLOCK/vendor/mesh"
create_minimal_crate "$EXCLUDED_MESH/independent" independent MIT
printf '\n[workspace]\n' >> "$EXCLUDED_MESH/independent/Cargo.toml"
run_expect_fail "rust-audit: independent workspace without a lock fails closed" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_WS_EXCLUDED_NOLOCK"
fixture_lock "$EXCLUDED_MESH/independent"
run_expect_pass "rust-audit: independent nested workspace with its own lock passes" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_WS_EXCLUDED_NOLOCK"

RUST_WS_ORPHAN="$TMP_DIR/rust-ws-orphan"
cp -R "$RUST_WS" "$RUST_WS_ORPHAN"
create_minimal_crate "$RUST_WS_ORPHAN/vendor/mesh/compiler/orphan" orphan MIT
run_expect_fail "rust-audit: uncovered non-member manifest fails closed" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_WS_ORPHAN"

RUST_STALE="$TMP_DIR/rust-stale"
cp -R "$RUST_WS" "$RUST_STALE"
STALE_MESH="$RUST_STALE/vendor/mesh"
create_minimal_crate "$STALE_MESH/compiler/new-dep" new-dep MIT
printf 'new-dep = { path = "../new-dep" }\n' >> "$STALE_MESH/compiler/app/Cargo.toml"
cp "$STALE_MESH/Cargo.lock" "$TMP_DIR/stale-lock-before"
: > "$AUDIT_TRACE"
run_expect_fail "rust-audit: stale lock fails real locked Cargo resolution" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_STALE"
run_expect_pass "rust-audit: stale lock was not rewritten" cmp "$TMP_DIR/stale-lock-before" "$STALE_MESH/Cargo.lock"
run_expect_pass "rust-audit: stale lock cannot reach the scanner as valid" test ! -s "$AUDIT_TRACE"

RUST_ORPHAN_LOCK="$TMP_DIR/rust-orphan-lock"
cp -R "$RUST_WS" "$RUST_ORPHAN_LOCK"
mkdir -p "$RUST_ORPHAN_LOCK/vendor/mesh/stray"
cp "$MESH_FIXTURE/Cargo.lock" "$RUST_ORPHAN_LOCK/vendor/mesh/stray/Cargo.lock"
run_expect_fail "rust-audit: orphan lockfile fails closed" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_ORPHAN_LOCK"

# ---------------------------------------------------------------------------
# 4. License checks: isolated JS/SPDX/eval tests, then full Rust gate checks.
# ---------------------------------------------------------------------------
echo "=== Verifying license-check gate ==="

cat > "$MOCK_BIN/cargo-deny" <<'DENY'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = --version ]; then
  echo "cargo-deny 0.22.1-mock"
  exit 0
fi
manifest=""
config=""
has_workspace=0
has_locked=0
while [ $# -gt 0 ]; do
  case "$1" in
    --manifest-path) manifest="$2"; shift 2 ;;
    --workspace) has_workspace=1; shift ;;
    --config) config="$2"; shift 2 ;;
    --locked) has_locked=1; shift ;;
    check) shift; break ;;
    *) exit 2 ;;
  esac
done
[ "${1:-}" = licenses ] && [ -f "$manifest" ] && [ -f "$config" ] || exit 2
[ "$has_workspace" = 1 ] && [ "$has_locked" = 1 ] || exit 2
printf '%s\n' "$manifest" >> "$DENY_TRACE"
# Simulate rejection only for GPL on a package actually in this resolved graph,
# including an excluded vendored path dependency. This is a scanner contract
# spy, not a substitute for the mandatory real cargo-deny CI job.
graph="$("$REAL_CARGO" metadata --locked --offline --all-features --format-version 1 --manifest-path "$manifest")"
python3 -c 'import json,sys; g=json.load(sys.stdin); n={p["id"] for p in g["resolve"]["nodes"]}; sys.exit(any(p["id"] in n and p.get("license")=="GPL-3.0-only" for p in g["packages"]))' <<< "$graph"
DENY
chmod +x "$MOCK_BIN/cargo-deny"
export CARGO_DENY_BIN="$MOCK_BIN/cargo-deny"

# 4a. Valid npm lockfile with MIT and (Apache-2.0 OR GPL-3.0-only) + valid SPDX header -> pass
LIC_OK="$TMP_DIR/lic-ok"
mkdir -p "$LIC_OK/web" "$LIC_OK/lib"
printf '// SPDX-License-Identifier: Apache-2.0\n' > "$LIC_OK/lib/ok.ts"
cat > "$LIC_OK/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "2.0.0", "dual-pkg": "1.0.0"}}
EOF
cat > "$LIC_OK/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {
      "name": "bind-web",
      "version": "0.0.1",
      "dependencies": {
        "solid-js": "2.0.0",
        "dual-pkg": "1.0.0"
      }
    },
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"},
    "node_modules/dual-pkg": {"version": "1.0.0", "license": "(Apache-2.0 OR GPL-3.0-only)"}
  }
}
EOF
run_expect_pass "licenses: compliant npm lockfile + Apache-2.0 SPDX header passes" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_OK"
run_expect_fail "licenses: missing npm binary fails closed when validating package-lock.json" \
  env NPM_BIN="$TMP_DIR/nonexistent-npm" NODE_BIN="$REAL_NODE" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_OK"

# 4a2. Proof that npm lockfile validation disables scripts and has zero side effects
LIC_NOSIDE="$TMP_DIR/lic-noside"
mkdir -p "$LIC_NOSIDE/web"
cat > "$LIC_NOSIDE/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "scripts": {
    "preinstall": "echo PWNED > script-ran.txt && exit 1",
    "install": "echo PWNED > script-ran.txt && exit 1",
    "postinstall": "echo PWNED > script-ran.txt && exit 1"
  },
  "dependencies": {
    "solid-js": "2.0.0"
  }
}
EOF
cat > "$LIC_NOSIDE/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {
      "name": "bind-web",
      "version": "0.0.1",
      "dependencies": {
        "solid-js": "2.0.0"
      }
    },
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
lock_before="$(cksum "$LIC_NOSIDE/web/package-lock.json")"
run_expect_pass "licenses: npm lockfile validation succeeds with lifecycle scripts disabled" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NOSIDE"
lock_after="$(cksum "$LIC_NOSIDE/web/package-lock.json")"
if [ ! -e "$LIC_NOSIDE/web/script-ran.txt" ] && [ ! -e "$LIC_NOSIDE/web/node_modules" ] && [ "$lock_before" = "$lock_after" ]; then
  echo "PASS: licenses: npm lockfile validation produced no scripts, no node_modules, and no lockfile mutation"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  echo "FAIL: licenses: npm lockfile validation had unexpected side effects" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# 4a3. Correct duplicate dependencies + optionalDependencies lockfile (real npm) -> pass
LIC_DUP_OPT="$TMP_DIR/lic-dup-opt"
mkdir -p "$LIC_DUP_OPT/web/vendor-opt"
cat > "$LIC_DUP_OPT/web/vendor-opt/package.json" <<'EOF'
{"name": "opt-local", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_DUP_OPT/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "dependencies": {
    "opt-local": "file:./vendor-opt"
  },
  "optionalDependencies": {
    "opt-local": "file:./vendor-opt"
  }
}
EOF
(cd "$LIC_DUP_OPT/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_pass "licenses: valid duplicate dependencies + optionalDependencies lockfile passes" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_DUP_OPT"

# 4a4. Stale transitive npm override fails closed; matching override passes
LIC_OVERRIDE_STALE="$TMP_DIR/lic-override-stale"
mkdir -p "$LIC_OVERRIDE_STALE/web"
cat > "$LIC_OVERRIDE_STALE/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "dependencies": {"parent-pkg": "1.0.0"},
  "overrides": {"child-pkg": "2.0.0"}
}
EOF
cat > "$LIC_OVERRIDE_STALE/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {"name": "bind-web", "version": "0.0.1", "dependencies": {"parent-pkg": "1.0.0"}},
    "node_modules/parent-pkg": {"version": "1.0.0", "license": "MIT", "dependencies": {"child-pkg": "^1.0.0"}},
    "node_modules/child-pkg": {"version": "1.5.0", "license": "MIT"}
  }
}
EOF
run_expect_fail "licenses: stale transitive npm override fails closed via real npm" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_OVERRIDE_STALE"

LIC_OVERRIDE_OK="$TMP_DIR/lic-override-ok"
mkdir -p "$LIC_OVERRIDE_OK/web"
cat > "$LIC_OVERRIDE_OK/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "dependencies": {"parent-pkg": "1.0.0"},
  "overrides": {"child-pkg": "2.0.0"}
}
EOF
cat > "$LIC_OVERRIDE_OK/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {"name": "bind-web", "version": "0.0.1", "dependencies": {"parent-pkg": "1.0.0"}},
    "node_modules/parent-pkg": {"version": "1.0.0", "license": "MIT", "dependencies": {"child-pkg": "^1.0.0"}},
    "node_modules/child-pkg": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
run_expect_pass "licenses: matching transitive npm override passes via real npm" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_OVERRIDE_OK"

# 4a5. Peer-only package without lockfile fails closed; valid peer lockfile passes; stale peer lockfile fails
LIC_PEER_NOLOCK="$TMP_DIR/lic-peer-nolock"
mkdir -p "$LIC_PEER_NOLOCK/web"
cat > "$LIC_PEER_NOLOCK/web/package.json" <<'EOF'
{"name": "bind-plugin", "version": "0.0.1", "private": true, "peerDependencies": {"react": "19.0.0"}}
EOF
run_expect_fail "licenses: peer-only package.json without package-lock.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_PEER_NOLOCK"

LIC_PEER_OK="$TMP_DIR/lic-peer-ok"
mkdir -p "$LIC_PEER_OK/web"
cat > "$LIC_PEER_OK/web/package.json" <<'EOF'
{"name": "bind-plugin", "version": "0.0.1", "private": true, "peerDependencies": {"react": "19.0.0"}}
EOF
cat > "$LIC_PEER_OK/web/package-lock.json" <<'EOF'
{
  "name": "bind-plugin",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {"name": "bind-plugin", "version": "0.0.1", "peerDependencies": {"react": "19.0.0"}},
    "node_modules/react": {"version": "19.0.0", "peer": true, "license": "MIT"}
  }
}
EOF
run_expect_pass "licenses: peer-only package.json with valid lockfile passes" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_PEER_OK"

LIC_PEER_STALE="$TMP_DIR/lic-peer-stale"
mkdir -p "$LIC_PEER_STALE/web"
cat > "$LIC_PEER_STALE/web/package.json" <<'EOF'
{"name": "bind-plugin", "version": "0.0.1", "private": true, "peerDependencies": {"react": "19.0.0"}}
EOF
cat > "$LIC_PEER_STALE/web/package-lock.json" <<'EOF'
{
  "name": "bind-plugin",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {"name": "bind-plugin", "version": "0.0.1", "peerDependencies": {"react": "19.0.0"}}
  }
}
EOF
run_expect_fail "licenses: peer-only package.json with stale lockfile fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_PEER_STALE"

# 4a6. npm private workspace linkage policy (distinct from external third-party packages)
LIC_NPM_WS_PRIV_OK="$TMP_DIR/lic-npm-ws-priv-ok"
mkdir -p "$LIC_NPM_WS_PRIV_OK/web/packages/ui" "$LIC_NPM_WS_PRIV_OK/web/packages/core"
cat > "$LIC_NPM_WS_PRIV_OK/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true,
  "workspaces": ["packages/*"],
  "dependencies": {
    "@bind/ui": "*",
    "@bind/core": "*"
  }
}
EOF
cat > "$LIC_NPM_WS_PRIV_OK/web/packages/ui/package.json" <<'EOF'
{"name": "@bind/ui", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_NPM_WS_PRIV_OK/web/packages/core/package.json" <<'EOF'
{"name": "@bind/core", "version": "0.0.1", "private": true, "license": "UNLICENSED"}
EOF
(cd "$LIC_NPM_WS_PRIV_OK/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_pass "licenses: private internal npm workspace packages (unlicensed and UNLICENSED) pass under workspace policy" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NPM_WS_PRIV_OK"

LIC_NPM_WS_PRIV_GPL="$TMP_DIR/lic-npm-ws-priv-gpl"
mkdir -p "$LIC_NPM_WS_PRIV_GPL/web/packages/ui"
cat > "$LIC_NPM_WS_PRIV_GPL/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true,
  "workspaces": ["packages/*"],
  "dependencies": {"@bind/ui": "*"}
}
EOF
cat > "$LIC_NPM_WS_PRIV_GPL/web/packages/ui/package.json" <<'EOF'
{"name": "@bind/ui", "version": "0.0.1", "private": true, "license": "GPL-3.0-only"}
EOF
(cd "$LIC_NPM_WS_PRIV_GPL/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_fail "licenses: private npm workspace package declaring GPL-3.0-only fails gate" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NPM_WS_PRIV_GPL"

LIC_NPM_WS_PRIV_TRANS_GPL="$TMP_DIR/lic-npm-ws-priv-trans-gpl"
mkdir -p "$LIC_NPM_WS_PRIV_TRANS_GPL/web/packages/ui"
cat > "$LIC_NPM_WS_PRIV_TRANS_GPL/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true,
  "workspaces": ["packages/*"],
  "dependencies": {"@bind/ui": "*"}
}
EOF
cat > "$LIC_NPM_WS_PRIV_TRANS_GPL/web/packages/ui/package.json" <<'EOF'
{"name": "@bind/ui", "version": "0.0.1", "private": true, "dependencies": {"copyleft-dep": "1.0.0"}}
EOF
cat > "$LIC_NPM_WS_PRIV_TRANS_GPL/web/package-lock.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {"name": "bind-web-root", "version": "0.0.1", "workspaces": ["packages/*"], "dependencies": {"@bind/ui": "*"}},
    "node_modules/@bind/ui": {"resolved": "packages/ui", "link": true},
    "node_modules/copyleft-dep": {"version": "1.0.0", "license": "GPL-3.0-only"},
    "packages/ui": {"name": "@bind/ui", "version": "0.0.1", "dependencies": {"copyleft-dep": "1.0.0"}}
  }
}
EOF
run_expect_fail "licenses: private npm workspace package with GPL-3.0 third-party dependency still fails gate" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NPM_WS_PRIV_TRANS_GPL"

LIC_NPM_WS_NONPRIV="$TMP_DIR/lic-npm-ws-nonpriv"
mkdir -p "$LIC_NPM_WS_NONPRIV/web/packages/sdk"
cat > "$LIC_NPM_WS_NONPRIV/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true,
  "workspaces": ["packages/*"],
  "dependencies": {"@bind/sdk": "*"}
}
EOF
cat > "$LIC_NPM_WS_NONPRIV/web/packages/sdk/package.json" <<'EOF'
{"name": "@bind/sdk", "version": "0.0.1"}
EOF
(cd "$LIC_NPM_WS_NONPRIV/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_fail "licenses: non-private npm workspace package without SPDX license fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NPM_WS_NONPRIV"

LIC_NPM_FILE_LINK_UNLIC="$TMP_DIR/lic-npm-file-link-unlic"
mkdir -p "$LIC_NPM_FILE_LINK_UNLIC/web/vendor-local"
cat > "$LIC_NPM_FILE_LINK_UNLIC/web/vendor-local/package.json" <<'EOF'
{"name": "vendor-local", "version": "1.0.0", "private": true}
EOF
cat > "$LIC_NPM_FILE_LINK_UNLIC/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "dependencies": {"vendor-local": "file:./vendor-local"}
}
EOF
(cd "$LIC_NPM_FILE_LINK_UNLIC/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_fail "licenses: non-workspace file: linked package claiming private:true without SPDX license fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NPM_FILE_LINK_UNLIC"

LIC_NPM_EXT_FORGED_PRIV="$TMP_DIR/lic-npm-ext-forged-priv"
mkdir -p "$LIC_NPM_EXT_FORGED_PRIV/web"
cat > "$LIC_NPM_EXT_FORGED_PRIV/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"evil-pkg": "1.0.0"}}
EOF
cat > "$LIC_NPM_EXT_FORGED_PRIV/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"evil-pkg": "1.0.0"}},
    "node_modules/evil-pkg": {"version": "1.0.0", "private": true}
  }
}
EOF
run_expect_fail "licenses: external node_modules package forging private:true without SPDX license fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NPM_EXT_FORGED_PRIV"

LIC_NPM_DANGLING_LINK="$TMP_DIR/lic-npm-dangling-link"
mkdir -p "$LIC_NPM_DANGLING_LINK/web"
cat > "$LIC_NPM_DANGLING_LINK/web/package.json" <<'EOF'
{"name": "bind-web", "private": true}
EOF
cat > "$LIC_NPM_DANGLING_LINK/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web"},
    "node_modules/sneaky-link": {"resolved": "../outside-repo", "link": true}
  }
}
EOF
run_expect_fail "licenses: path-escaping link:true entry in package-lock.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NPM_DANGLING_LINK"

# 4b. package.json with deps and no package-lock.json -> fail closed
LIC_NOLOCK="$TMP_DIR/lic-nolock"
mkdir -p "$LIC_NOLOCK/web"
cat > "$LIC_NOLOCK/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "2.0.0"}}
EOF
run_expect_fail "licenses: package.json without package-lock.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_NOLOCK"

# 4b2. Stale npm lockfiles (added dep, changed version, missing resolved entry, removed dep) -> fail closed
LIC_STALE_ADD="$TMP_DIR/lic-stale-add"
mkdir -p "$LIC_STALE_ADD/web"
cat > "$LIC_STALE_ADD/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "2.0.0", "added-dep": "1.0.0"}}
EOF
cat > "$LIC_STALE_ADD/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"solid-js": "2.0.0"}},
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
run_expect_fail "licenses: stale npm lockfile missing added dependency fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_STALE_ADD"

LIC_STALE_VER="$TMP_DIR/lic-stale-ver"
mkdir -p "$LIC_STALE_VER/web"
cat > "$LIC_STALE_VER/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "3.0.0"}}
EOF
cat > "$LIC_STALE_VER/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"solid-js": "2.0.0"}},
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
run_expect_fail "licenses: stale npm lockfile with changed dependency version fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_STALE_VER"

LIC_STALE_UNRESOLVED="$TMP_DIR/lic-stale-unresolved"
mkdir -p "$LIC_STALE_UNRESOLVED/web"
cat > "$LIC_STALE_UNRESOLVED/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "2.0.0"}}
EOF
cat > "$LIC_STALE_UNRESOLVED/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"solid-js": "2.0.0"}}
  }
}
EOF
run_expect_fail "licenses: npm lockfile missing resolved node_modules entry fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_STALE_UNRESOLVED"

LIC_STALE_REMOVED="$TMP_DIR/lic-stale-removed"
mkdir -p "$LIC_STALE_REMOVED/web"
cat > "$LIC_STALE_REMOVED/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {}}
EOF
cat > "$LIC_STALE_REMOVED/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"solid-js": "2.0.0"}},
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
run_expect_fail "licenses: stale npm lockfile retaining removed dependency fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_STALE_REMOVED"

# 4b3. Orphan package-lock.json without corresponding package.json -> fail closed
LIC_ORPHAN_LOCK="$TMP_DIR/lic-orphan-lock"
mkdir -p "$LIC_ORPHAN_LOCK/web"
cat > "$LIC_ORPHAN_LOCK/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web"},
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
run_expect_fail "licenses: orphan package-lock.json without corresponding package.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_ORPHAN_LOCK"

# 4b4. npm-shrinkwrap.json is rejected fail-closed (standalone and when shadowing package-lock.json)
LIC_SHRINKWRAP_ONLY="$TMP_DIR/lic-shrinkwrap-only"
mkdir -p "$LIC_SHRINKWRAP_ONLY/web"
cat > "$LIC_SHRINKWRAP_ONLY/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "2.0.0"}}
EOF
cat > "$LIC_SHRINKWRAP_ONLY/web/npm-shrinkwrap.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"solid-js": "2.0.0"}},
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
run_expect_fail "licenses: standalone npm-shrinkwrap.json fails closed under supply-chain policy" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SHRINKWRAP_ONLY"

LIC_SHRINKWRAP_SHADOW="$TMP_DIR/lic-shrinkwrap-shadow"
mkdir -p "$LIC_SHRINKWRAP_SHADOW/web"
cp "$LIC_OK/web/package.json" "$LIC_SHRINKWRAP_SHADOW/web/package.json"
cp "$LIC_OK/web/package-lock.json" "$LIC_SHRINKWRAP_SHADOW/web/package-lock.json"
cat > "$LIC_SHRINKWRAP_SHADOW/web/npm-shrinkwrap.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"solid-js": "2.0.0", "dual-pkg": "1.0.0"}},
    "node_modules/solid-js": {"version": "2.0.0", "license": "GPL-3.0-only"},
    "node_modules/dual-pkg": {"version": "1.0.0", "license": "MIT"}
  }
}
EOF
run_expect_fail "licenses: npm-shrinkwrap.json shadowing package-lock.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SHRINKWRAP_SHADOW"

# 4b5. Source-aware file: archive validation (swapped same-name/version archive, in-place mutation, tampered lock license, on-disk dir mutation)
LIC_FILE_ARCHIVE_OK="$TMP_DIR/lic-file-archive-ok"
mkdir -p "$LIC_FILE_ARCHIVE_OK/web/archives"
ARCHIVE_SRC_MIT="$TMP_DIR/archive-src-mit/package"
ARCHIVE_SRC_GPL="$TMP_DIR/archive-src-gpl/package"
mkdir -p "$ARCHIVE_SRC_MIT" "$ARCHIVE_SRC_GPL"
cat > "$ARCHIVE_SRC_MIT/package.json" <<'EOF'
{"name": "local-pkg", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$ARCHIVE_SRC_GPL/package.json" <<'EOF'
{"name": "local-pkg", "version": "1.0.0", "license": "GPL-3.0-only"}
EOF
tar -czf "$LIC_FILE_ARCHIVE_OK/web/archives/local-pkg-mit.tgz" -C "$TMP_DIR/archive-src-mit" package
tar -czf "$LIC_FILE_ARCHIVE_OK/web/archives/local-pkg-gpl.tgz" -C "$TMP_DIR/archive-src-gpl" package
cat > "$LIC_FILE_ARCHIVE_OK/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "dependencies": {
    "local-pkg": "file:./archives/local-pkg-mit.tgz"
  }
}
EOF
(cd "$LIC_FILE_ARCHIVE_OK/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_pass "licenses: compliant local file: tarball archive passes source + SRI + embedded manifest checks" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_FILE_ARCHIVE_OK"

LIC_FILE_ARCHIVE_SWAP="$TMP_DIR/lic-file-archive-swap"
cp -R "$LIC_FILE_ARCHIVE_OK" "$LIC_FILE_ARCHIVE_SWAP"
cat > "$LIC_FILE_ARCHIVE_SWAP/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "dependencies": {
    "local-pkg": "file:./archives/local-pkg-gpl.tgz"
  }
}
EOF
run_expect_fail "licenses: swapped same-name/version file: archive fails closed despite stale lockfile" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_FILE_ARCHIVE_SWAP"

LIC_FILE_ARCHIVE_SWAP_TAMPER="$TMP_DIR/lic-file-archive-swap-tamper"
cp -R "$LIC_FILE_ARCHIVE_SWAP" "$LIC_FILE_ARCHIVE_SWAP_TAMPER"
"$REAL_NODE" -e '
const fs = require("fs");
const p = process.argv[1];
const lock = JSON.parse(fs.readFileSync(p, "utf8"));
lock.packages[""].dependencies["local-pkg"] = "file:./archives/local-pkg-gpl.tgz";
fs.writeFileSync(p, JSON.stringify(lock, null, 2));
' "$LIC_FILE_ARCHIVE_SWAP_TAMPER/web/package-lock.json"
run_expect_fail "licenses: swapped file: archive with tampered root lock spec still fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_FILE_ARCHIVE_SWAP_TAMPER"

LIC_FILE_ARCHIVE_INPLACE="$TMP_DIR/lic-file-archive-inplace"
cp -R "$LIC_FILE_ARCHIVE_OK" "$LIC_FILE_ARCHIVE_INPLACE"
cp "$LIC_FILE_ARCHIVE_OK/web/archives/local-pkg-gpl.tgz" "$LIC_FILE_ARCHIVE_INPLACE/web/archives/local-pkg-mit.tgz"
run_expect_fail "licenses: in-place modified file: archive fails SRI integrity check" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_FILE_ARCHIVE_INPLACE"

LIC_FILE_ARCHIVE_EMBEDDED_GPL="$TMP_DIR/lic-file-archive-embedded-gpl"
cp -R "$LIC_FILE_ARCHIVE_SWAP" "$LIC_FILE_ARCHIVE_EMBEDDED_GPL"
(cd "$LIC_FILE_ARCHIVE_EMBEDDED_GPL/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
"$REAL_NODE" -e '
const fs = require("fs");
const p = process.argv[1];
const lock = JSON.parse(fs.readFileSync(p, "utf8"));
lock.packages["node_modules/local-pkg"].license = "MIT";
fs.writeFileSync(p, JSON.stringify(lock, null, 2));
' "$LIC_FILE_ARCHIVE_EMBEDDED_GPL/web/package-lock.json"
run_expect_fail "licenses: file: archive with GPL embedded package.json fails even if lockfile license is forged as MIT" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_FILE_ARCHIVE_EMBEDDED_GPL"

LIC_FILE_DIR_TAMPER_GPL="$TMP_DIR/lic-file-dir-tamper-gpl"
cp -R "$LIC_DUP_OPT" "$LIC_FILE_DIR_TAMPER_GPL"
cat > "$LIC_FILE_DIR_TAMPER_GPL/web/vendor-opt/package.json" <<'EOF'
{"name": "opt-local", "version": "1.0.0", "license": "GPL-3.0-only"}
EOF
run_expect_fail "licenses: local file: directory edited on disk to GPL-3.0-only fails despite MIT lockfile" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_FILE_DIR_TAMPER_GPL"

LIC_FILE_DIR_TAMPER_UNLIC="$TMP_DIR/lic-file-dir-tamper-unlic"
cp -R "$LIC_DUP_OPT" "$LIC_FILE_DIR_TAMPER_UNLIC"
cat > "$LIC_FILE_DIR_TAMPER_UNLIC/web/vendor-opt/package.json" <<'EOF'
{"name": "opt-local", "version": "1.0.0"}
EOF
run_expect_fail "licenses: local file: directory removing license on disk fails despite MIT lockfile" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_FILE_DIR_TAMPER_UNLIC"

# 4b6. Removing workspaces declaration with stale lockfile entry cannot let nested manifest dependencies escape
LIC_REMOVED_WS="$TMP_DIR/lic-removed-ws"
cp -R "$LIC_NPM_WS_PRIV_OK" "$LIC_REMOVED_WS"
cat > "$LIC_REMOVED_WS/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true
}
EOF
cat > "$LIC_REMOVED_WS/web/packages/ui/package.json" <<'EOF'
{
  "name": "@bind/ui",
  "version": "0.0.1",
  "private": true,
  "dependencies": {
    "untracked-gpl-pkg": "1.0.0"
  }
}
EOF
run_expect_fail "licenses: removed workspaces declaration with stale lockfile entry fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_REMOVED_WS"

LIC_REMOVED_WS_STRIPPED="$TMP_DIR/lic-removed-ws-stripped"
cp -R "$LIC_REMOVED_WS" "$LIC_REMOVED_WS_STRIPPED"
"$REAL_NODE" -e '
const fs = require("fs");
const p = process.argv[1];
const lock = JSON.parse(fs.readFileSync(p, "utf8"));
delete lock.packages[""].workspaces;
delete lock.packages[""].dependencies;
fs.writeFileSync(p, JSON.stringify(lock, null, 2));
' "$LIC_REMOVED_WS_STRIPPED/web/package-lock.json"
run_expect_fail "licenses: removed workspaces with stripped root lock metadata still covers omitted nested package.json" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_REMOVED_WS_STRIPPED"

# 4b6b. Symlinked npm manifests, lockfiles, shrinkwraps, and package dirs must fail closed
LIC_SYM_SHRINKWRAP="$TMP_DIR/lic-sym-shrinkwrap"
mkdir -p "$LIC_SYM_SHRINKWRAP/web"
cp "$LIC_OK/web/package.json" "$LIC_SYM_SHRINKWRAP/web/package.json"
cp "$LIC_OK/web/package-lock.json" "$LIC_SYM_SHRINKWRAP/web/package-lock.json"
cat > "$LIC_SYM_SHRINKWRAP/web/hidden-shrinkwrap.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"solid-js": "2.0.0", "dual-pkg": "1.0.0"}},
    "node_modules/solid-js": {"version": "2.0.0", "license": "GPL-3.0-only"},
    "node_modules/dual-pkg": {"version": "1.0.0", "license": "MIT"}
  }
}
EOF
ln -s hidden-shrinkwrap.json "$LIC_SYM_SHRINKWRAP/web/npm-shrinkwrap.json"
run_expect_fail "licenses: symlinked npm-shrinkwrap.json shadowing package-lock.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SYM_SHRINKWRAP"

LIC_SYM_LOCK="$TMP_DIR/lic-sym-lock"
mkdir -p "$LIC_SYM_LOCK/web"
cat > "$LIC_SYM_LOCK/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"copyleft-pkg": "1.0.0"}}
EOF
cat > "$LIC_SYM_LOCK/web/hidden-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"copyleft-pkg": "1.0.0"}},
    "node_modules/copyleft-pkg": {"version": "1.0.0", "license": "GPL-3.0-only"}
  }
}
EOF
ln -s hidden-lock.json "$LIC_SYM_LOCK/web/package-lock.json"
run_expect_fail "licenses: symlinked package-lock.json cannot satisfy ancestor lock coverage and fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SYM_LOCK"

LIC_SYM_PKG="$TMP_DIR/lic-sym-pkg"
mkdir -p "$LIC_SYM_PKG/web"
cat > "$LIC_SYM_PKG/web/hidden-pkg.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "2.0.0"}}
EOF
ln -s hidden-pkg.json "$LIC_SYM_PKG/web/package.json"
run_expect_fail "licenses: symlinked package.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SYM_PKG"

LIC_SYM_DIR="$TMP_DIR/lic-sym-dir"
mkdir -p "$LIC_SYM_DIR/repo/web" "$LIC_SYM_DIR/outside-pkg"
cat > "$LIC_SYM_DIR/outside-pkg/package.json" <<'EOF'
{"name": "outside-app", "private": true, "dependencies": {"solid-js": "2.0.0"}}
EOF
ln -s "$LIC_SYM_DIR/outside-pkg" "$LIC_SYM_DIR/repo/web/linked-app"
run_expect_fail "licenses: symlinked directory containing package.json fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SYM_DIR/repo"

LIC_SYM_OUTSIDE="$TMP_DIR/lic-symlink-outside"
mkdir -p "$LIC_SYM_OUTSIDE/repo/web" "$LIC_SYM_OUTSIDE/outside"
ln -s "$LIC_SYM_OUTSIDE/outside" "$LIC_SYM_OUTSIDE/repo/web/external"
run_expect_fail "licenses: do not follow directory links outside the scan root" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SYM_OUTSIDE/repo"

# 4b6b2. Stop delegated npm validation of unsafe inventory before subprocess access (traced via NPM_BIN)
NPM_TRACE_LOG="$TMP_DIR/npm-trace.log"
cat > "$MOCK_BIN/npm-trace" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$NPM_TRACE_LOG"
exec "$REAL_NPM" "\$@"
EOF
chmod +x "$MOCK_BIN/npm-trace"

assert_npm_trace_count() {
  local name="$1"
  local expected_mode="$2"
  local actual=0
  if [ -f "$NPM_TRACE_LOG" ]; then
    actual="$(wc -l < "$NPM_TRACE_LOG" | tr -d ' ')"
  fi
  if [ "$expected_mode" = "zero" ] && [ "$actual" -eq 0 ]; then
    echo "PASS: $name (npm invocations=0)"
    PASS_COUNT=$((PASS_COUNT + 1))
  elif [ "$expected_mode" = "nonzero" ] && [ "$actual" -gt 0 ]; then
    echo "PASS: $name (npm invocations=$actual)"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "FAIL: $name (expected $expected_mode npm invocations, got $actual)" >&2
    [ -f "$NPM_TRACE_LOG" ] && cat "$NPM_TRACE_LOG" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

LIC_EXT_WS_NO_NPM="$TMP_DIR/lic-ext-ws-no-npm"
mkdir -p "$LIC_EXT_WS_NO_NPM/repo/web/packages/ok" "$LIC_EXT_WS_NO_NPM/outside/evil"
cat > "$LIC_EXT_WS_NO_NPM/repo/web/packages/ok/package.json" <<'EOF'
{"name": "@bind/ok", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_EXT_WS_NO_NPM/repo/web/package.json" <<'EOF'
{"name": "bind-web-root", "version": "0.0.1", "private": true, "workspaces": ["packages/*"]}
EOF
(cd "$LIC_EXT_WS_NO_NPM/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
cat > "$LIC_EXT_WS_NO_NPM/outside/evil/package.json" <<'EOF'
{"name": "@evil/outside", "version": "1.0.0", "license": "MIT"}
EOF
ln -s "$LIC_EXT_WS_NO_NPM/outside/evil" "$LIC_EXT_WS_NO_NPM/repo/web/packages/evil"
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: external workspace symlink fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EXT_WS_NO_NPM/repo"
assert_npm_trace_count "licenses: external workspace symlink triggers zero npm query/ci subprocesses" "zero"

LIC_ESC_WS_PATTERN="$TMP_DIR/lic-esc-ws-pattern"
mkdir -p "$LIC_ESC_WS_PATTERN/repo/web" "$LIC_ESC_WS_PATTERN/outside/evil"
cat > "$LIC_ESC_WS_PATTERN/outside/evil/package.json" <<'EOF'
{"name": "@evil/outside", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_ESC_WS_PATTERN/repo/web/package.json" <<'EOF'
{"name": "bind-web-root", "version": "0.0.1", "private": true, "workspaces": ["../outside/*"]}
EOF
cat > "$LIC_ESC_WS_PATTERN/repo/web/package-lock.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "packages": {"": {"name": "bind-web-root", "version": "0.0.1", "workspaces": ["../outside/*"]}}
}
EOF
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: escaping workspace pattern ../outside/* fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_ESC_WS_PATTERN/repo"
assert_npm_trace_count "licenses: escaping workspace pattern triggers zero npm query/ci subprocesses" "zero"

# 4b6b3. Exact parent component boundaries keep in-checkout ..assets valid and handle root equality/cycles intentionally
LIC_DOTDOT_ASSETS_TOP="$TMP_DIR/lic-dotdot-assets-top"
mkdir -p "$LIC_DOTDOT_ASSETS_TOP/repo/..assets" "$LIC_DOTDOT_ASSETS_TOP/repo/docs"
printf 'bind-logo\n' > "$LIC_DOTDOT_ASSETS_TOP/repo/..assets/logo.txt"
ln -s "../..assets" "$LIC_DOTDOT_ASSETS_TOP/repo/docs/assets-link"
run_expect_pass "licenses: in-checkout top-level ..assets symlink passes exact boundary containment" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_DOTDOT_ASSETS_TOP/repo"

LIC_DOTDOT_ASSETS_PKG="$TMP_DIR/lic-dotdot-assets-pkg"
mkdir -p "$LIC_DOTDOT_ASSETS_PKG/repo/web/..assets/vendor-pkg"
cat > "$LIC_DOTDOT_ASSETS_PKG/repo/web/..assets/vendor-pkg/package.json" <<'EOF'
{"name": "vendor-pkg", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_DOTDOT_ASSETS_PKG/repo/web/package.json" <<'EOF'
{"name": "bind-web", "version": "0.0.1", "private": true, "dependencies": {"vendor-pkg": "file:./..assets/vendor-pkg"}}
EOF
(cd "$LIC_DOTDOT_ASSETS_PKG/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
rm -f "$NPM_TRACE_LOG"
run_expect_pass "licenses: in-checkout ..assets local file: package passes exact boundary containment" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_DOTDOT_ASSETS_PKG/repo"
assert_npm_trace_count "licenses: safe ..assets inventory delegates to npm validation" "nonzero"

LIC_ROOT_EQ_CLEAN="$TMP_DIR/lic-root-eq-clean"
mkdir -p "$LIC_ROOT_EQ_CLEAN/repo/docs"
printf '# docs\n' > "$LIC_ROOT_EQ_CLEAN/repo/docs/readme.md"
ln -s ".." "$LIC_ROOT_EQ_CLEAN/repo/docs/root-link"
run_expect_pass "licenses: root-equality symlink in clean non-npm repo terminates without external traversal" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_ROOT_EQ_CLEAN/repo"

LIC_CYCLE_CLEAN="$TMP_DIR/lic-cycle-clean"
mkdir -p "$LIC_CYCLE_CLEAN/repo/a" "$LIC_CYCLE_CLEAN/repo/b"
ln -s "../b" "$LIC_CYCLE_CLEAN/repo/a/to-b"
ln -s "../a" "$LIC_CYCLE_CLEAN/repo/b/to-a"
run_expect_pass "licenses: mutual in-checkout directory cycle without npm files terminates cleanly" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_CYCLE_CLEAN/repo"

LIC_ROOT_EQ_WITH_NPM="$TMP_DIR/lic-root-eq-with-npm"
mkdir -p "$LIC_ROOT_EQ_WITH_NPM/repo/docs" "$LIC_ROOT_EQ_WITH_NPM/repo/web"
cp "$LIC_OK/web/package.json" "$LIC_ROOT_EQ_WITH_NPM/repo/web/package.json"
cp "$LIC_OK/web/package-lock.json" "$LIC_ROOT_EQ_WITH_NPM/repo/web/package-lock.json"
ln -s ".." "$LIC_ROOT_EQ_WITH_NPM/repo/docs/root-link"
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: root-equality symlink exposing repo npm manifests fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_ROOT_EQ_WITH_NPM/repo"
assert_npm_trace_count "licenses: root-equality symlink exposing npm manifests triggers zero npm subprocesses" "zero"

LIC_CHAIN_ESCAPE="$TMP_DIR/lic-chain-escape"
mkdir -p "$LIC_CHAIN_ESCAPE/repo/web" "$LIC_CHAIN_ESCAPE/repo/a" "$LIC_CHAIN_ESCAPE/outside"
cp "$LIC_OK/web/package.json" "$LIC_CHAIN_ESCAPE/repo/web/package.json"
cp "$LIC_OK/web/package-lock.json" "$LIC_CHAIN_ESCAPE/repo/web/package-lock.json"
ln -s "../a" "$LIC_CHAIN_ESCAPE/repo/web/hop"
ln -s "$LIC_CHAIN_ESCAPE/outside" "$LIC_CHAIN_ESCAPE/repo/a/escape"
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: chained in-checkout symlink escaping scan root fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_CHAIN_ESCAPE/repo"
assert_npm_trace_count "licenses: chained external symlink triggers zero npm subprocesses" "zero"

LIC_ELOOP_CYCLE="$TMP_DIR/lic-eloop-cycle"
mkdir -p "$LIC_ELOOP_CYCLE/repo/web"
cp "$LIC_OK/web/package.json" "$LIC_ELOOP_CYCLE/repo/web/package.json"
cp "$LIC_OK/web/package-lock.json" "$LIC_ELOOP_CYCLE/repo/web/package-lock.json"
ln -s "b" "$LIC_ELOOP_CYCLE/repo/web/a"
ln -s "a" "$LIC_ELOOP_CYCLE/repo/web/b"
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: ELOOP cyclic symlink fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_ELOOP_CYCLE/repo"
assert_npm_trace_count "licenses: ELOOP cyclic symlink triggers zero npm subprocesses" "zero"

# 4b6b4. Authority-boundary preflight for unprefixed npm specs, excluded-name workspace symlinks/dirs, and POSIX backslash subdirs
# 4b6b4a. Unprefixed local dependency paths and disallowed source specs fail closed with zero npm invocations
LIC_UNPREFIXED_REL="$TMP_DIR/lic-unprefixed-rel"
mkdir -p "$LIC_UNPREFIXED_REL/repo/web" "$LIC_UNPREFIXED_REL/outside-pkg"
cat > "$LIC_UNPREFIXED_REL/outside-pkg/package.json" <<'EOF'
{"name": "outside-pkg", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_UNPREFIXED_REL/repo/web/package.json" <<'EOF'
{"name": "bind-web", "version": "0.0.1", "private": true, "dependencies": {"outside-pkg": "../../outside-pkg"}}
EOF
cat > "$LIC_UNPREFIXED_REL/repo/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {"": {"name": "bind-web", "version": "0.0.1", "dependencies": {"outside-pkg": "../../outside-pkg"}}}
}
EOF
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: unprefixed relative external dep ../../outside-pkg fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_UNPREFIXED_REL/repo"
assert_npm_trace_count "licenses: unprefixed relative external dep triggers zero npm subprocesses" "zero"

LIC_UNPREFIXED_ABS="$TMP_DIR/lic-unprefixed-abs"
mkdir -p "$LIC_UNPREFIXED_ABS/repo/web" "$LIC_UNPREFIXED_ABS/outside-pkg"
cat > "$LIC_UNPREFIXED_ABS/outside-pkg/package.json" <<'EOF'
{"name": "outside-pkg", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_UNPREFIXED_ABS/repo/web/package.json" <<EOF
{"name": "bind-web", "version": "0.0.1", "private": true, "dependencies": {"outside-pkg": "$LIC_UNPREFIXED_ABS/outside-pkg"}}
EOF
cat > "$LIC_UNPREFIXED_ABS/repo/web/package-lock.json" <<EOF
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {"": {"name": "bind-web", "version": "0.0.1", "dependencies": {"outside-pkg": "$LIC_UNPREFIXED_ABS/outside-pkg"}}}
}
EOF
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: unprefixed absolute external dep fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_UNPREFIXED_ABS/repo"
assert_npm_trace_count "licenses: unprefixed absolute external dep triggers zero npm subprocesses" "zero"

LIC_TILDE_DEP="$TMP_DIR/lic-tilde-dep"
mkdir -p "$LIC_TILDE_DEP/repo/web"
cat > "$LIC_TILDE_DEP/repo/web/package.json" <<'EOF'
{"name": "bind-web", "version": "0.0.1", "private": true, "dependencies": {"outside-home": "~/outside-pkg", "outside-file-home": "file:~/outside-pkg"}}
EOF
cat > "$LIC_TILDE_DEP/repo/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {"": {"name": "bind-web", "version": "0.0.1", "dependencies": {"outside-home": "~/outside-pkg", "outside-file-home": "file:~/outside-pkg"}}}
}
EOF
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: home-tilde local dep paths ~/ and file:~/ fail closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_TILDE_DEP/repo"
assert_npm_trace_count "licenses: home-tilde local dep paths trigger zero npm subprocesses" "zero"

LIC_GIT_FILE_DEP="$TMP_DIR/lic-git-file-dep"
mkdir -p "$LIC_GIT_FILE_DEP/repo/web"
cat > "$LIC_GIT_FILE_DEP/repo/web/package.json" <<EOF
{"name": "bind-web", "version": "0.0.1", "private": true, "dependencies": {"ext-git": "git+file://$LIC_UNPREFIXED_REL/outside-pkg"}}
EOF
cat > "$LIC_GIT_FILE_DEP/repo/web/package-lock.json" <<EOF
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {"": {"name": "bind-web", "version": "0.0.1", "dependencies": {"ext-git": "git+file://$LIC_UNPREFIXED_REL/outside-pkg"}}}
}
EOF
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: git+file:// dependency spec fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_GIT_FILE_DEP/repo"
assert_npm_trace_count "licenses: git+file:// dependency spec triggers zero npm subprocesses" "zero"

LIC_UNPREFIXED_OVERRIDE="$TMP_DIR/lic-unprefixed-override"
mkdir -p "$LIC_UNPREFIXED_OVERRIDE/repo/web" "$LIC_UNPREFIXED_OVERRIDE/outside-pkg"
cat > "$LIC_UNPREFIXED_OVERRIDE/outside-pkg/package.json" <<'EOF'
{"name": "solid-js", "version": "2.0.0", "license": "MIT"}
EOF
cat > "$LIC_UNPREFIXED_OVERRIDE/repo/web/package.json" <<'EOF'
{"name": "bind-web", "version": "0.0.1", "private": true, "dependencies": {"solid-js": "2.0.0"}, "overrides": {"solid-js": "../../outside-pkg"}}
EOF
cat > "$LIC_UNPREFIXED_OVERRIDE/repo/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {"name": "bind-web", "version": "0.0.1", "dependencies": {"solid-js": "2.0.0"}},
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: unprefixed external override ../../outside-pkg fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_UNPREFIXED_OVERRIDE/repo"
assert_npm_trace_count "licenses: unprefixed external override triggers zero npm subprocesses" "zero"

LIC_UNPREFIXED_SAFE="$TMP_DIR/lic-unprefixed-safe"
mkdir -p "$LIC_UNPREFIXED_SAFE/repo/web/vendor-mit"
cat > "$LIC_UNPREFIXED_SAFE/repo/web/vendor-mit/package.json" <<'EOF'
{"name": "vendor-mit", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_UNPREFIXED_SAFE/repo/web/package.json" <<'EOF'
{"name": "bind-web", "version": "0.0.1", "private": true, "dependencies": {"vendor-mit": "./vendor-mit"}}
EOF
(cd "$LIC_UNPREFIXED_SAFE/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
rm -f "$NPM_TRACE_LOG"
run_expect_pass "licenses: safe unprefixed in-checkout local dep ./vendor-mit passes" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_UNPREFIXED_SAFE/repo"
assert_npm_trace_count "licenses: safe unprefixed in-checkout local dep delegates to npm validation" "nonzero"

# 4b6b4b. Excluded-name workspace symlinks and excluded-parent workspace trees fail closed before npm; safe excluded-name workspaces pass
LIC_EXCL_NAME_SYM="$TMP_DIR/lic-excl-name-sym"
mkdir -p "$LIC_EXCL_NAME_SYM/repo/web/packages/ok" "$LIC_EXCL_NAME_SYM/outside/evil"
cat > "$LIC_EXCL_NAME_SYM/repo/web/packages/ok/package.json" <<'EOF'
{"name": "@bind/ok", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_EXCL_NAME_SYM/repo/web/package.json" <<'EOF'
{"name": "bind-web-root", "version": "0.0.1", "private": true, "workspaces": ["packages/*"]}
EOF
(cd "$LIC_EXCL_NAME_SYM/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
cat > "$LIC_EXCL_NAME_SYM/outside/evil/package.json" <<'EOF'
{"name": "@evil/dist", "version": "1.0.0", "license": "MIT"}
EOF
ln -s "$LIC_EXCL_NAME_SYM/outside/evil" "$LIC_EXCL_NAME_SYM/repo/web/packages/dist"
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: excluded-name workspace symlink packages/dist -> outside fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EXCL_NAME_SYM/repo"
assert_npm_trace_count "licenses: excluded-name workspace symlink packages/dist triggers zero npm subprocesses" "zero"

LIC_EXCL_PARENT_SYM="$TMP_DIR/lic-excl-parent-sym"
mkdir -p "$LIC_EXCL_PARENT_SYM/repo/web/dist/ok" "$LIC_EXCL_PARENT_SYM/outside/evil"
cat > "$LIC_EXCL_PARENT_SYM/repo/web/dist/ok/package.json" <<'EOF'
{"name": "@bind/dist-ok", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_EXCL_PARENT_SYM/repo/web/package.json" <<'EOF'
{"name": "bind-web-root", "version": "0.0.1", "private": true, "workspaces": ["dist/*"]}
EOF
(cd "$LIC_EXCL_PARENT_SYM/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
cat > "$LIC_EXCL_PARENT_SYM/outside/evil/package.json" <<'EOF'
{"name": "@evil/outside", "version": "1.0.0", "license": "MIT"}
EOF
ln -s "$LIC_EXCL_PARENT_SYM/outside/evil" "$LIC_EXCL_PARENT_SYM/repo/web/dist/evil"
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: excluded-parent workspace symlink dist/evil -> outside fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EXCL_PARENT_SYM/repo"
assert_npm_trace_count "licenses: excluded-parent workspace symlink dist/evil triggers zero npm subprocesses" "zero"

LIC_EXCL_PARENT_EXT_DEP="$TMP_DIR/lic-excl-parent-ext-dep"
mkdir -p "$LIC_EXCL_PARENT_EXT_DEP/repo/web/dist/app" "$LIC_EXCL_PARENT_EXT_DEP/outside/evil"
cat > "$LIC_EXCL_PARENT_EXT_DEP/outside/evil/package.json" <<'EOF'
{"name": "evil", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_EXCL_PARENT_EXT_DEP/repo/web/dist/app/package.json" <<'EOF'
{"name": "@bind/dist-app", "version": "0.0.1", "private": true, "dependencies": {"evil": "../../../../outside/evil"}}
EOF
cat > "$LIC_EXCL_PARENT_EXT_DEP/repo/web/package.json" <<'EOF'
{"name": "bind-web-root", "version": "0.0.1", "private": true, "workspaces": ["dist/*"]}
EOF
cat > "$LIC_EXCL_PARENT_EXT_DEP/repo/web/package-lock.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {"": {"name": "bind-web-root", "version": "0.0.1", "workspaces": ["dist/*"]}}
}
EOF
rm -f "$NPM_TRACE_LOG"
run_expect_fail "licenses: excluded-parent workspace member with unprefixed external dep fails closed" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EXCL_PARENT_EXT_DEP/repo"
assert_npm_trace_count "licenses: excluded-parent workspace external dep triggers zero npm subprocesses" "zero"

LIC_EXCL_PARENT_SAFE="$TMP_DIR/lic-excl-parent-safe"
mkdir -p "$LIC_EXCL_PARENT_SAFE/repo/web/dist/app"
cat > "$LIC_EXCL_PARENT_SAFE/repo/web/dist/app/package.json" <<'EOF'
{"name": "@bind/dist-app", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_EXCL_PARENT_SAFE/repo/web/package.json" <<'EOF'
{"name": "bind-web-root", "version": "0.0.1", "private": true, "workspaces": ["dist/*"]}
EOF
(cd "$LIC_EXCL_PARENT_SAFE/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
rm -f "$NPM_TRACE_LOG"
run_expect_pass "licenses: safe workspace inside excluded-name directory dist/app passes" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EXCL_PARENT_SAFE/repo"
assert_npm_trace_count "licenses: safe excluded-name workspace delegates to npm validation" "nonzero"

# 4b6b4c. POSIX literal backslash basenames and subdirs pass exact boundary containment
LIC_POSIX_BS_LINK="$TMP_DIR/lic-posix-bs-link"
mkdir -p "$LIC_POSIX_BS_LINK/repo/..\assets" "$LIC_POSIX_BS_LINK/repo/docs"
printf 'bind-logo\n' > "$LIC_POSIX_BS_LINK/repo/..\assets/logo.txt"
ln -s "../..\assets" "$LIC_POSIX_BS_LINK/repo/docs/bs-assets-link"
run_expect_pass "licenses: POSIX literal backslash basename ..\\assets symlink passes exact boundary containment" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_POSIX_BS_LINK/repo"

LIC_POSIX_BS_NPM="$TMP_DIR/lic-posix-bs-npm"
mkdir -p "$LIC_POSIX_BS_NPM/repo/..\assets/vendor-mit" "$LIC_POSIX_BS_NPM/repo/web/packages/ok" "$LIC_POSIX_BS_NPM/repo/web/..\assets"
cat > "$LIC_POSIX_BS_NPM/repo/..\assets/vendor-mit/package.json" <<'EOF'
{"name": "vendor-mit", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_POSIX_BS_NPM/repo/..\assets/package.json" <<'EOF'
{"name": "bs-app", "version": "0.0.1", "private": true, "dependencies": {"vendor-mit": "./vendor-mit"}}
EOF
(cd "$LIC_POSIX_BS_NPM/repo/..\assets" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
cat > "$LIC_POSIX_BS_NPM/repo/web/packages/ok/package.json" <<'EOF'
{"name": "@bind/ok", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_POSIX_BS_NPM/repo/web/package.json" <<'EOF'
{"name": "bind-web-root", "version": "0.0.1", "private": true, "workspaces": ["packages/*"]}
EOF
(cd "$LIC_POSIX_BS_NPM/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
printf 'static\n' > "$LIC_POSIX_BS_NPM/repo/web/..\assets/note.txt"
ln -s "./..\assets" "$LIC_POSIX_BS_NPM/repo/web/bs-assets-link"
rm -f "$NPM_TRACE_LOG"
run_expect_pass "licenses: POSIX literal backslash npm subdir ..\\assets and safe workspace pass" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_POSIX_BS_NPM/repo"
assert_npm_trace_count "licenses: POSIX literal backslash npm subdir and safe workspace delegate to npm" "nonzero"

LIC_OVERRIDE_DOLLAR_REF="$TMP_DIR/lic-override-dollar-ref"
mkdir -p "$LIC_OVERRIDE_DOLLAR_REF/repo/web/vendor-mit"
cat > "$LIC_OVERRIDE_DOLLAR_REF/repo/web/vendor-mit/package.json" <<'EOF'
{"name": "vendor-mit", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_OVERRIDE_DOLLAR_REF/repo/web/package.json" <<'EOF'
{
  "name": "bind-web",
  "version": "0.0.1",
  "private": true,
  "dependencies": {"vendor-mit": "file:./vendor-mit"},
  "overrides": {"vendor-mit": "$vendor-mit"}
}
EOF
(cd "$LIC_OVERRIDE_DOLLAR_REF/repo/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
rm -f "$NPM_TRACE_LOG"
run_expect_pass "licenses: valid npm \$dep override reference passes preflight and npm validation" \
  env NPM_BIN="$MOCK_BIN/npm-trace" "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_OVERRIDE_DOLLAR_REF/repo"
assert_npm_trace_count "licenses: valid npm \$dep override reference delegates to npm" "nonzero"

# 4b6c. Authoritative npm workspace resolution supports brace patterns + active links + removed-member controls
LIC_BRACE_WS_OK="$TMP_DIR/lic-brace-ws-ok"
mkdir -p "$LIC_BRACE_WS_OK/web/packages/ui" "$LIC_BRACE_WS_OK/web/packages/core" "$LIC_BRACE_WS_OK/web/shared-lib"
cat > "$LIC_BRACE_WS_OK/web/shared-lib/package.json" <<'EOF'
{"name": "shared-lib", "version": "1.0.0", "license": "MIT"}
EOF
cat > "$LIC_BRACE_WS_OK/web/packages/ui/package.json" <<'EOF'
{
  "name": "@bind/ui",
  "version": "0.0.1",
  "private": true,
  "dependencies": {"shared-lib": "file:../../shared-lib"}
}
EOF
cat > "$LIC_BRACE_WS_OK/web/packages/core/package.json" <<'EOF'
{"name": "@bind/core", "version": "0.0.1", "private": true, "license": "UNLICENSED"}
EOF
cat > "$LIC_BRACE_WS_OK/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true,
  "workspaces": ["packages/{ui,core}"],
  "dependencies": {"@bind/ui": "*", "@bind/core": "*"}
}
EOF
(cd "$LIC_BRACE_WS_OK/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_pass "licenses: brace workspace pattern packages/{ui,core} with active file: link passes via npm workspace resolution" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_BRACE_WS_OK"

LIC_BRACE_MULTI_OK="$TMP_DIR/lic-brace-multi-ok"
mkdir -p "$LIC_BRACE_MULTI_OK/web/apps/console" "$LIC_BRACE_MULTI_OK/web/packages/ui"
cat > "$LIC_BRACE_MULTI_OK/web/apps/console/package.json" <<'EOF'
{"name": "@bind/console", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_BRACE_MULTI_OK/web/packages/ui/package.json" <<'EOF'
{"name": "@bind/ui", "version": "0.0.1", "private": true}
EOF
cat > "$LIC_BRACE_MULTI_OK/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true,
  "workspaces": ["{apps,packages}/*"]
}
EOF
(cd "$LIC_BRACE_MULTI_OK/web" && "$REAL_NPM" install --package-lock-only --ignore-scripts --offline --no-audit --no-fund --cache "$TMP_DIR/npm-gen-cache" >/dev/null 2>&1)
run_expect_pass "licenses: multi-root brace workspace pattern {apps,packages}/* passes via npm workspace resolution" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_BRACE_MULTI_OK"

LIC_BRACE_WS_REMOVED="$TMP_DIR/lic-brace-ws-removed"
cp -R "$LIC_BRACE_WS_OK" "$LIC_BRACE_WS_REMOVED"
cat > "$LIC_BRACE_WS_REMOVED/web/package.json" <<'EOF'
{
  "name": "bind-web-root",
  "version": "0.0.1",
  "private": true,
  "workspaces": ["packages/{core}"],
  "dependencies": {"@bind/core": "*"}
}
EOF
cat > "$LIC_BRACE_WS_REMOVED/web/packages/ui/package.json" <<'EOF'
{
  "name": "@bind/ui",
  "version": "0.0.1",
  "private": true,
  "dependencies": {"untracked-gpl-pkg": "1.0.0"}
}
EOF
"$REAL_NODE" -e '
const fs = require("fs");
const p = process.argv[1];
const lock = JSON.parse(fs.readFileSync(p, "utf8"));
lock.packages[""].workspaces = ["packages/{core}"];
lock.packages[""].dependencies = {"@bind/core": "*"};
fs.writeFileSync(p, JSON.stringify(lock, null, 2));
' "$LIC_BRACE_WS_REMOVED/web/package-lock.json"
run_expect_fail "licenses: brace workspace removing a member still rejects stale lockfile entry and omitted manifest deps" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_BRACE_WS_REMOVED"

LIC_BRACE_LINK_GPL="$TMP_DIR/lic-brace-link-gpl"
cp -R "$LIC_BRACE_WS_OK" "$LIC_BRACE_LINK_GPL"
cat > "$LIC_BRACE_LINK_GPL/web/shared-lib/package.json" <<'EOF'
{"name": "shared-lib", "version": "1.0.0", "license": "GPL-3.0-only"}
EOF
run_expect_fail "licenses: active file: link from brace workspace edited to GPL-3.0-only fails gate" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_BRACE_LINK_GPL"

LIC_BRACE_LINK_PRIV_UNLIC="$TMP_DIR/lic-brace-link-priv-unlic"
cp -R "$LIC_BRACE_WS_OK" "$LIC_BRACE_LINK_PRIV_UNLIC"
cat > "$LIC_BRACE_LINK_PRIV_UNLIC/web/shared-lib/package.json" <<'EOF'
{"name": "shared-lib", "version": "1.0.0", "private": true}
EOF
run_expect_fail "licenses: active file: link from brace workspace cannot inherit private workspace exemption" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_BRACE_LINK_PRIV_UNLIC"

# 4b7. Valid unused optional overrides and optional peerDependencies remain allowed
LIC_OPT_OVERRIDE_PEER_OK="$TMP_DIR/lic-opt-override-peer-ok"
mkdir -p "$LIC_OPT_OVERRIDE_PEER_OK/web"
cat > "$LIC_OPT_OVERRIDE_PEER_OK/web/package.json" <<'EOF'
{
  "name": "bind-plugin",
  "version": "0.0.1",
  "private": true,
  "dependencies": {"solid-js": "2.0.0"},
  "peerDependencies": {"react": "19.0.0"},
  "peerDependenciesMeta": {"react": {"optional": true}},
  "overrides": {"optional-unused-pkg": "2.0.0"}
}
EOF
cat > "$LIC_OPT_OVERRIDE_PEER_OK/web/package-lock.json" <<'EOF'
{
  "name": "bind-plugin",
  "version": "0.0.1",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {
      "name": "bind-plugin",
      "version": "0.0.1",
      "dependencies": {"solid-js": "2.0.0"},
      "peerDependencies": {"react": "19.0.0"},
      "peerDependenciesMeta": {"react": {"optional": true}}
    },
    "node_modules/solid-js": {"version": "2.0.0", "license": "MIT"}
  }
}
EOF
run_expect_pass "licenses: valid unused override + optional peerDependencies passes" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_OPT_OVERRIDE_PEER_OK"

# 4c. Disallowed GPL-3.0-only npm dependency -> fail
LIC_GPL="$TMP_DIR/lic-gpl"
mkdir -p "$LIC_GPL/web"
cat > "$LIC_GPL/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"copyleft-pkg": "1.0.0"}}
EOF
cat > "$LIC_GPL/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"copyleft-pkg": "1.0.0"}},
    "node_modules/copyleft-pkg": {"version": "1.0.0", "license": "GPL-3.0-only"}
  }
}
EOF
run_expect_fail "licenses: GPL-3.0-only npm dependency fails gate" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_GPL"

# 4c2. Inherited Object.prototype property name must not bypass packageOverrides,
# while explicit own-property packageOverrides still work
LIC_PROTO="$TMP_DIR/lic-proto"
mkdir -p "$LIC_PROTO/web"
cat > "$LIC_PROTO/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"constructor": "1.0.0", "toString": "1.0.0"}}
EOF
cat > "$LIC_PROTO/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"constructor": "1.0.0", "toString": "1.0.0"}},
    "node_modules/constructor": {"version": "1.0.0", "license": "GPL-3.0-only"},
    "node_modules/toString": {"version": "1.0.0", "license": "GPL-3.0-only"}
  }
}
EOF
run_expect_fail "licenses: inherited object properties do not match npm packageOverrides" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_PROTO"

LIC_OWN_OVERRIDE="$TMP_DIR/lic-own-override"
mkdir -p "$LIC_OWN_OVERRIDE/web"
cat > "$LIC_OWN_OVERRIDE/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"reviewed-pkg": "1.2.3"}}
EOF
cat > "$LIC_OWN_OVERRIDE/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"reviewed-pkg": "1.2.3"}},
    "node_modules/reviewed-pkg": {"version": "1.2.3", "license": "MPL-2.0"}
  }
}
EOF
cat > "$TMP_DIR/override-policy.json" <<'EOF'
{
  "allowedSpdx": ["MIT"],
  "packageOverrides": {
    "reviewed-pkg@1.2.3": "Reviewed legal exception"
  },
  "forbiddenEvalPathTokens": [],
  "inPlaceMeasuredEvalTokens": []
}
EOF
run_expect_pass "licenses: explicit own-property packageOverrides allows reviewed package" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_OWN_OVERRIDE" --policy "$TMP_DIR/override-policy.json"

# 4d. Compound AND with AGPL -> fail
LIC_AND_AGPL="$TMP_DIR/lic-and-agpl"
mkdir -p "$LIC_AND_AGPL/web"
cat > "$LIC_AND_AGPL/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"mixed-pkg": "1.0.0"}}
EOF
cat > "$LIC_AND_AGPL/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"mixed-pkg": "1.0.0"}},
    "node_modules/mixed-pkg": {"version": "1.0.0", "license": "(MIT AND AGPL-3.0-only)"}
  }
}
EOF
run_expect_fail "licenses: (MIT AND AGPL-3.0-only) npm dependency fails gate" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_AND_AGPL"

# 4e. Missing license on npm dependency -> fail closed
LIC_MISSING="$TMP_DIR/lic-missing"
mkdir -p "$LIC_MISSING/web"
cat > "$LIC_MISSING/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"unlicensed-pkg": "1.0.0"}}
EOF
cat > "$LIC_MISSING/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web", "dependencies": {"unlicensed-pkg": "1.0.0"}},
    "node_modules/unlicensed-pkg": {"version": "1.0.0"}
  }
}
EOF
run_expect_fail "licenses: missing license field on npm dependency fails closed" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_MISSING"

# 4f. Disallowed SPDX-License-Identifier source header -> fail
LIC_SPDX_BAD="$TMP_DIR/lic-spdx-bad"
mkdir -p "$LIC_SPDX_BAD/lib"
printf '// SPDX-License-Identifier: AGPL-3.0-only\n' > "$LIC_SPDX_BAD/lib/bad.ts"
run_expect_fail "licenses: disallowed SPDX-License-Identifier header fails gate" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_SPDX_BAD"

# 4g. Eval corpus hygiene: prohibited dataset fails, in-place score evidence passes, copyleft dataset/source fails
LIC_EVAL_BAD="$TMP_DIR/lic-eval-bad"
mkdir -p "$LIC_EVAL_BAD/evals/fixtures"
printf '{}\n' > "$LIC_EVAL_BAD/evals/fixtures/loghub-2.0-sample.json"
run_expect_fail "licenses: prohibited Loghub-2.0 fixture under evals/ fails gate (B9)" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EVAL_BAD"

LIC_EVAL_SCORE_OK="$TMP_DIR/lic-eval-score-ok"
mkdir -p "$LIC_EVAL_SCORE_OK/evals/scores" "$LIC_EVAL_SCORE_OK/evals/results"
cat > "$LIC_EVAL_SCORE_OK/evals/scores/signal-ios-scores.json" <<'EOF'
{"repo": "signalapp/Signal-iOS", "mode": "in-place", "callsite_resolution_rate": 0.94, "parse_failure_rate": 0.01}
EOF
printf '# Firefox iOS in-place score summary\n- callsite_resolution_rate: 0.95\n' > "$LIC_EVAL_SCORE_OK/evals/results/firefox-ios-score.md"
run_expect_pass "licenses: permitted in-place copyleft score evidence under evals/ passes" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EVAL_SCORE_OK"

LIC_EVAL_COPYLEFT_FIXTURE="$TMP_DIR/lic-eval-copyleft-fixture"
mkdir -p "$LIC_EVAL_COPYLEFT_FIXTURE/evals/fixtures/signal-ios"
printf '{"line": "imported log"}\n' > "$LIC_EVAL_COPYLEFT_FIXTURE/evals/fixtures/signal-ios/sample.ndjson"
run_expect_fail "licenses: imported Signal-iOS fixture under evals/ fails gate (B9)" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EVAL_COPYLEFT_FIXTURE"

LIC_EVAL_COPYLEFT_SRC="$TMP_DIR/lic-eval-copyleft-src"
mkdir -p "$LIC_EVAL_COPYLEFT_SRC/evals/corpus/element-x-ios"
printf 'func log(_ msg: String) {}\n' > "$LIC_EVAL_COPYLEFT_SRC/evals/corpus/element-x-ios/Logger.swift"
run_expect_fail "licenses: imported Element-X-iOS source under evals/ fails gate (B9)" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EVAL_COPYLEFT_SRC"

LIC_EVAL_COPYLEFT_PAYLOAD="$TMP_DIR/lic-eval-copyleft-payload"
mkdir -p "$LIC_EVAL_COPYLEFT_PAYLOAD/evals/scores"
cat > "$LIC_EVAL_COPYLEFT_PAYLOAD/evals/scores/element-x-ios-scores.json" <<'EOF'
{"repo": "element-hq/element-x-ios", "lines": ["raw log line that must not be stored"]}
EOF
run_expect_fail "licenses: disguised copyleft corpus payload in score-named JSON fails gate (B9)" \
  "$REAL_NODE" "$SCRIPT_DIR/check-licenses.mjs" --root "$LIC_EVAL_COPYLEFT_PAYLOAD"

# 4h. Full Rust + repository license gate, including fail-closed paths.
run_expect_fail "licenses: empty Mesh checkout fails closed" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$EMPTY_REPO"
run_expect_fail "licenses: missing root lock fails closed" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$RUST_NO_LOCK"
run_expect_fail "licenses: missing cargo-deny binary fails closed" \
  env CARGO_DENY_BIN="$TMP_DIR/nonexistent-deny" "$SCRIPT_DIR/gate-licenses.sh" --root "$RUST_CLEAN"
run_expect_pass "licenses: compliant root passes mock cargo-deny" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$RUST_CLEAN"

: > "$DENY_TRACE"
run_expect_pass "licenses: all five locked Mesh graphs reach cargo-deny" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$RUST_WS"
run_expect_pass "licenses: exactly the five lock-root manifests reach cargo-deny" \
  cmp "$EXPECTED_MANIFESTS" "$DENY_TRACE"

# Prove rejected licenses cannot disappear in a separate graph or in an
# excluded path dependency that has no standalone lock. Require the mock
# scanner's trace so discovery failure alone does not satisfy these tests.
for target in Cargo.toml fuzz/Cargo.toml registry/Cargo.toml tools/durable-jobs-bench/rust/Cargo.toml tools/performance/rust/Cargo.toml third_party/transitive/Cargo.toml; do
  LIC_RUST_BAD="$TMP_DIR/lic-rust-bad"
  rm -rf "$LIC_RUST_BAD"
  cp -R "$RUST_WS" "$LIC_RUST_BAD"
  bad_mesh="$LIC_RUST_BAD/vendor/mesh"
  if [ "$target" = Cargo.toml ]; then
    target=compiler/helper/Cargo.toml
  fi
  sed -i.bak 's/license = "MIT"/license = "GPL-3.0-only"/' "$bad_mesh/$target"
  : > "$DENY_TRACE"
  run_expect_fail "licenses: rejected license in resolved $target fails gate" \
    "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_BAD"
  run_expect_pass "licenses: $target rejection came from a graph scanner, all five roots checked" \
    test "$(wc -l < "$DENY_TRACE")" -eq 5
done

# A root package with a member is not a single-package check.
LIC_RUST_ROOT_PKG_WS_BAD="$TMP_DIR/lic-rust-root-pkg-ws-bad"
root_pkg="$LIC_RUST_ROOT_PKG_WS_BAD/vendor/mesh"
create_minimal_crate "$root_pkg" root-pkg MIT
create_minimal_crate "$root_pkg/member-bad" member-bad GPL-3.0-only
printf '\n[workspace]\nmembers = ["member-bad"]\n' >> "$root_pkg/Cargo.toml"
fixture_lock "$root_pkg"
: > "$DENY_TRACE"
run_expect_fail "licenses: root package plus workspace member scanned with --workspace" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_ROOT_PKG_WS_BAD"
run_expect_pass "licenses: root package workspace reached scanner" test -s "$DENY_TRACE"

run_expect_fail "licenses: uncovered manifest fails closed" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$RUST_WS_ORPHAN"
run_expect_fail "licenses: stale lock fails closed" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$RUST_STALE"
run_expect_fail "licenses: orphan lock fails closed" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$RUST_ORPHAN_LOCK"

# Full gate also includes the repository license checker, not just Mesh.
LIC_COMBINED="$TMP_DIR/lic-combined"
cp -R "$RUST_CLEAN" "$LIC_COMBINED"
mkdir -p "$LIC_COMBINED/lib"
printf '// SPDX-License-Identifier: GPL-3.0-only\n' > "$LIC_COMBINED/lib/bad.ts"
run_expect_fail "licenses: disallowed Bind SPDX still fails full gate after Mesh passes" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_COMBINED"

echo "=== Summary: passed=$PASS_COUNT failed=$FAIL_COUNT ==="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
