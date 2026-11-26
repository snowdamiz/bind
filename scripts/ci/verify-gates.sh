#!/usr/bin/env bash
# Pass/fail verification harness for Bind CI gates (T0.1.7).
# Exercises every gate in an isolated temp workspace with BOTH passing and
# deliberately failing cases — including seeded secrets (T0.1.7 explicit check).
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
    printf '%s\n' "$out" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  elif printf '%s\n' "$out" | grep -qF "$raw_secret" || { [ -f "$report_file" ] && grep -qF "$raw_secret" "$report_file"; }; then
    echo "FAIL (secret leaked unredacted in output or report): $name" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  elif [ -n "$expected_rule" ] && ! { [ -f "$report_file" ] && grep -qF "\"RuleID\": \"$expected_rule\"" "$report_file"; }; then
    echo "FAIL (expected rule '$expected_rule' not matched in report): $name" >&2
    printf '%s\n' "$out" >&2
    [ -f "$report_file" ] && cat "$report_file" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    echo "PASS (failed as expected, redacted, rule=$expected_rule): $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  fi
}

# ---------------------------------------------------------------------------
# 1. Secret scanning gate (real gitleaks binary)
# ---------------------------------------------------------------------------
echo "=== Verifying secret-scan gate ==="

# Baseline: real Bind repo working tree + git history must pass
run_expect_pass "secrets: real repo working tree + git history clean" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$REPO_ROOT" --config "$REPO_ROOT/.gitleaks.toml" --git --log-opts HEAD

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
run_expect_fail "secrets: seeded secret in git history still fails --git scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --git
run_expect_fail "secrets: seeded secret in base..head range fails scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --log-opts "${BASE_COMMIT}..${HEAD_COMMIT}"
run_expect_pass "secrets: clean base..head range passes scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --log-opts "${LEAK_COMMIT}..${HEAD_COMMIT}"

# 1e. Malformed git revision ranges and invalid --log-opts must fail closed (gitleaks 8.30.1 regression)
for bad_range in "deadbeef..HEAD" "HEAD..deadbeef" "..HEAD" "HEAD.." "HEAD..HEAD..HEAD" "${BLOB_OID}..HEAD" "nonexistent-ref" "--bogus-flag" "   "; do
  run_expect_fail "secrets: malformed --log-opts '$bad_range' fails closed" \
    "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --log-opts "$bad_range"
done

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
MOCK_BIN="$TMP_DIR/mock-bin"
mkdir -p "$MOCK_BIN"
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
# 3. Rust native/ cargo audit gate
# ---------------------------------------------------------------------------
echo "=== Verifying rust-cargo-audit gate ==="

run_expect_pass "rust-audit: repo without native crates skips cleanly" \
  "$SCRIPT_DIR/gate-rust-audit.sh" --root "$EMPTY_REPO"

cat > "$MOCK_BIN/cargo-audit" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "audit" ] && [ "${2:-}" = "--version" ]; then
  echo "cargo-audit 0.23.0-mock"
  exit 0
fi
if [ "${1:-}" != "audit" ]; then
  echo "expected 'audit' subcommand, got: $*" >&2
  exit 2
fi
lockfile=""
shift
while [ $# -gt 0 ]; do
  case "$1" in
    --file)
      lockfile="$2"
      shift 2
      ;;
    --deny|--db)
      shift 2
      ;;
    --no-fetch)
      shift
      ;;
    *)
      echo "unexpected cargo-audit arg: $1" >&2
      exit 2
      ;;
  esac
done
if grep -q 'vulnerable-crate' "$lockfile"; then
  echo "Crate: vulnerable-crate" >&2
  echo "ID: RUSTSEC-0000-0000" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$MOCK_BIN/cargo-audit"

# 3a. Crate without Cargo.lock -> fail closed
RUST_NO_LOCK="$TMP_DIR/rust-no-lock"
mkdir -p "$RUST_NO_LOCK/native/mesh-codec"
printf '[package]\nname = "mesh-codec"\nversion = "0.1.0"\n' > "$RUST_NO_LOCK/native/mesh-codec/Cargo.toml"
run_expect_fail "rust-audit: native/ crate without Cargo.lock fails closed" \
  env CARGO_AUDIT_BIN="$MOCK_BIN/cargo-audit" "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_NO_LOCK"

# 3b. Crate with Cargo.lock but missing cargo-audit binary -> fail closed
RUST_CLEAN="$TMP_DIR/rust-clean"
mkdir -p "$RUST_CLEAN/native/mesh-codec"
printf '[package]\nname = "mesh-codec"\nversion = "0.1.0"\n' > "$RUST_CLEAN/native/mesh-codec/Cargo.toml"
printf 'version = 4\n\n[[package]]\nname = "mesh-codec"\nversion = "0.1.0"\n' > "$RUST_CLEAN/native/mesh-codec/Cargo.lock"
run_expect_fail "rust-audit: native/ crate with missing cargo-audit fails closed" \
  env PATH="/usr/bin:/bin" CARGO_AUDIT_BIN="" HOME="$TMP_DIR/empty-home" "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_CLEAN"

# 3c. Clean crate with Cargo.lock -> pass
run_expect_pass "rust-audit: clean native/ crate passes" \
  env CARGO_AUDIT_BIN="$MOCK_BIN/cargo-audit" "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_CLEAN"

# 3d. Vulnerable dependency in Cargo.lock -> fail
RUST_VULN="$TMP_DIR/rust-vuln"
mkdir -p "$RUST_VULN/native/mesh-codec"
printf '[package]\nname = "mesh-codec"\nversion = "0.1.0"\n' > "$RUST_VULN/native/mesh-codec/Cargo.toml"
printf 'version = 4\n\n[[package]]\nname = "vulnerable-crate"\nversion = "0.0.1"\n' > "$RUST_VULN/native/mesh-codec/Cargo.lock"
run_expect_fail "rust-audit: vulnerable crate in Cargo.lock fails gate" \
  env CARGO_AUDIT_BIN="$MOCK_BIN/cargo-audit" "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_VULN"

# 3e. Workspace under native/ with root Cargo.lock covers member crates -> pass
RUST_WS="$TMP_DIR/rust-ws"
mkdir -p "$RUST_WS/native/mesh-codec"
printf '[workspace]\nmembers = ["mesh-codec"]\n' > "$RUST_WS/native/Cargo.toml"
printf 'version = 4\n\n[[package]]\nname = "mesh-codec"\nversion = "0.1.0"\n' > "$RUST_WS/native/Cargo.lock"
printf '[package]\nname = "mesh-codec"\nversion = "0.1.0"\n' > "$RUST_WS/native/mesh-codec/Cargo.toml"
run_expect_pass "rust-audit: native/ workspace root Cargo.lock covers members" \
  env CARGO_AUDIT_BIN="$MOCK_BIN/cargo-audit" "$SCRIPT_DIR/gate-rust-audit.sh" --root "$RUST_WS"

# ---------------------------------------------------------------------------
# 4. License check gate (cargo-deny + npm lockfiles + SPDX + eval B9 hygiene)
# ---------------------------------------------------------------------------
echo "=== Verifying license-check gate ==="

cat > "$MOCK_BIN/cargo-deny" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
  echo "cargo-deny 0.22.1-mock"
  exit 0
fi
manifest=""
config=""
while [ $# -gt 0 ]; do
  case "$1" in
    --manifest-path)
      manifest="$2"
      shift 2
      ;;
    --config)
      config="$2"
      shift 2
      ;;
    --locked)
      shift
      ;;
    check)
      shift
      break
      ;;
    *)
      echo "unexpected cargo-deny arg: $1" >&2
      exit 2
      ;;
  esac
done
if [ "${1:-}" != "licenses" ] || [ -z "$manifest" ] || [ ! -f "$config" ]; then
  echo "invalid cargo-deny invocation: manifest=$manifest config=$config check=${1:-}" >&2
  exit 2
fi
if grep -q 'GPL-3.0' "$manifest"; then
  echo "error[rejected]: failed to satisfy license requirements (GPL-3.0)" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$MOCK_BIN/cargo-deny"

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
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_OK"

# 4b. package.json with deps and no package-lock.json -> fail closed
LIC_NOLOCK="$TMP_DIR/lic-nolock"
mkdir -p "$LIC_NOLOCK/web"
cat > "$LIC_NOLOCK/web/package.json" <<'EOF'
{"name": "bind-web", "private": true, "dependencies": {"solid-js": "2.0.0"}}
EOF
run_expect_fail "licenses: package.json without package-lock.json fails closed" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_NOLOCK"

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
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_STALE_ADD"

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
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_STALE_VER"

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
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_STALE_UNRESOLVED"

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
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_STALE_REMOVED"

# 4c. Disallowed GPL-3.0-only npm dependency -> fail
LIC_GPL="$TMP_DIR/lic-gpl"
mkdir -p "$LIC_GPL/web"
cat > "$LIC_GPL/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web"},
    "node_modules/copyleft-pkg": {"version": "1.0.0", "license": "GPL-3.0-only"}
  }
}
EOF
run_expect_fail "licenses: GPL-3.0-only npm dependency fails gate" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_GPL"

# 4c2. Inherited Object.prototype property name must not bypass packageOverrides
LIC_PROTO="$TMP_DIR/lic-proto"
mkdir -p "$LIC_PROTO/web"
cat > "$LIC_PROTO/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web"},
    "node_modules/constructor": {"version": "1.0.0", "license": "GPL-3.0-only"},
    "node_modules/toString": {"version": "1.0.0", "license": "GPL-3.0-only"}
  }
}
EOF
run_expect_fail "licenses: inherited object properties do not match npm packageOverrides" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_PROTO"

# 4d. Compound AND with AGPL -> fail
LIC_AND_AGPL="$TMP_DIR/lic-and-agpl"
mkdir -p "$LIC_AND_AGPL/web"
cat > "$LIC_AND_AGPL/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web"},
    "node_modules/mixed-pkg": {"version": "1.0.0", "license": "(MIT AND AGPL-3.0-only)"}
  }
}
EOF
run_expect_fail "licenses: (MIT AND AGPL-3.0-only) npm dependency fails gate" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_AND_AGPL"

# 4e. Missing license on npm dependency -> fail closed
LIC_MISSING="$TMP_DIR/lic-missing"
mkdir -p "$LIC_MISSING/web"
cat > "$LIC_MISSING/web/package-lock.json" <<'EOF'
{
  "name": "bind-web",
  "lockfileVersion": 3,
  "packages": {
    "": {"name": "bind-web"},
    "node_modules/unlicensed-pkg": {"version": "1.0.0"}
  }
}
EOF
run_expect_fail "licenses: missing license field on npm dependency fails closed" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_MISSING"

# 4f. Disallowed SPDX-License-Identifier source header -> fail
LIC_SPDX_BAD="$TMP_DIR/lic-spdx-bad"
mkdir -p "$LIC_SPDX_BAD/lib"
printf '// SPDX-License-Identifier: AGPL-3.0-only\n' > "$LIC_SPDX_BAD/lib/bad.ts"
run_expect_fail "licenses: disallowed SPDX-License-Identifier header fails gate" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_SPDX_BAD"

# 4g. Eval corpus hygiene: prohibited dataset fails, in-place score evidence passes, copyleft dataset/source fails
LIC_EVAL_BAD="$TMP_DIR/lic-eval-bad"
mkdir -p "$LIC_EVAL_BAD/evals/fixtures"
printf '{}\n' > "$LIC_EVAL_BAD/evals/fixtures/loghub-2.0-sample.json"
run_expect_fail "licenses: prohibited Loghub-2.0 fixture under evals/ fails gate (B9)" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_EVAL_BAD"

LIC_EVAL_SCORE_OK="$TMP_DIR/lic-eval-score-ok"
mkdir -p "$LIC_EVAL_SCORE_OK/evals/scores" "$LIC_EVAL_SCORE_OK/evals/results"
cat > "$LIC_EVAL_SCORE_OK/evals/scores/signal-ios-scores.json" <<'EOF'
{"repo": "signalapp/Signal-iOS", "mode": "in-place", "callsite_resolution_rate": 0.94, "parse_failure_rate": 0.01}
EOF
printf '# Firefox iOS in-place score summary\n- callsite_resolution_rate: 0.95\n' > "$LIC_EVAL_SCORE_OK/evals/results/firefox-ios-score.md"
run_expect_pass "licenses: permitted in-place copyleft score evidence under evals/ passes" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_EVAL_SCORE_OK"

LIC_EVAL_COPYLEFT_FIXTURE="$TMP_DIR/lic-eval-copyleft-fixture"
mkdir -p "$LIC_EVAL_COPYLEFT_FIXTURE/evals/fixtures/signal-ios"
printf '{"line": "imported log"}\n' > "$LIC_EVAL_COPYLEFT_FIXTURE/evals/fixtures/signal-ios/sample.ndjson"
run_expect_fail "licenses: imported Signal-iOS fixture under evals/ fails gate (B9)" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_EVAL_COPYLEFT_FIXTURE"

LIC_EVAL_COPYLEFT_SRC="$TMP_DIR/lic-eval-copyleft-src"
mkdir -p "$LIC_EVAL_COPYLEFT_SRC/evals/corpus/element-x-ios"
printf 'func log(_ msg: String) {}\n' > "$LIC_EVAL_COPYLEFT_SRC/evals/corpus/element-x-ios/Logger.swift"
run_expect_fail "licenses: imported Element-X-iOS source under evals/ fails gate (B9)" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_EVAL_COPYLEFT_SRC"

LIC_EVAL_COPYLEFT_PAYLOAD="$TMP_DIR/lic-eval-copyleft-payload"
mkdir -p "$LIC_EVAL_COPYLEFT_PAYLOAD/evals/scores"
cat > "$LIC_EVAL_COPYLEFT_PAYLOAD/evals/scores/element-x-ios-scores.json" <<'EOF'
{"repo": "element-hq/element-x-ios", "lines": ["raw log line that must not be stored"]}
EOF
run_expect_fail "licenses: disguised copyleft corpus payload in score-named JSON fails gate (B9)" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_EVAL_COPYLEFT_PAYLOAD"

# 4h. Rust native/ license check via cargo-deny (missing binary -> fail closed, pass -> pass, GPL -> fail)
LIC_RUST_OK="$TMP_DIR/lic-rust-ok"
mkdir -p "$LIC_RUST_OK/native/mesh-codec"
printf '[package]\nname = "mesh-codec"\nversion = "0.1.0"\nlicense = "MIT OR Apache-2.0"\n' > "$LIC_RUST_OK/native/mesh-codec/Cargo.toml"
run_expect_fail "licenses: native/ Rust crate with missing cargo-deny fails closed" \
  env PATH="/usr/bin:/bin" CARGO_DENY_BIN="" NODE_BIN="$(command -v node)" HOME="$TMP_DIR/empty-home" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_OK"
run_expect_pass "licenses: compliant native/ Rust crate passes cargo-deny" \
  env CARGO_DENY_BIN="$MOCK_BIN/cargo-deny" "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_OK"

LIC_RUST_BAD="$TMP_DIR/lic-rust-bad"
mkdir -p "$LIC_RUST_BAD/native/mesh-bad"
printf '[package]\nname = "mesh-bad"\nversion = "0.1.0"\nlicense = "GPL-3.0-only"\n' > "$LIC_RUST_BAD/native/mesh-bad/Cargo.toml"
run_expect_fail "licenses: GPL-3.0 native/ Rust crate fails cargo-deny" \
  env CARGO_DENY_BIN="$MOCK_BIN/cargo-deny" "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_BAD"

# 4i. Root native/ Cargo workspace must NOT skip independent excluded or nested workspace crates
LIC_RUST_WS_EXCLUDED_BAD="$TMP_DIR/lic-rust-ws-excluded-bad"
mkdir -p "$LIC_RUST_WS_EXCLUDED_BAD/native/mesh-codec" "$LIC_RUST_WS_EXCLUDED_BAD/native/mesh-excluded"
cat > "$LIC_RUST_WS_EXCLUDED_BAD/native/Cargo.toml" <<'EOF'
[workspace]
members = ["mesh-codec"]
exclude = ["mesh-excluded"]
EOF
printf '[package]\nname = "mesh-codec"\nversion = "0.1.0"\nlicense = "MIT"\n' > "$LIC_RUST_WS_EXCLUDED_BAD/native/mesh-codec/Cargo.toml"
printf '[package]\nname = "mesh-excluded"\nversion = "0.1.0"\nlicense = "GPL-3.0-only"\n' > "$LIC_RUST_WS_EXCLUDED_BAD/native/mesh-excluded/Cargo.toml"
run_expect_fail "licenses: excluded independent crate under native/ workspace is audited and fails on GPL-3.0" \
  env CARGO_DENY_BIN="$MOCK_BIN/cargo-deny" "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_WS_EXCLUDED_BAD"

LIC_RUST_WS_EXCLUDED_OK="$TMP_DIR/lic-rust-ws-excluded-ok"
mkdir -p "$LIC_RUST_WS_EXCLUDED_OK/native/mesh-codec" "$LIC_RUST_WS_EXCLUDED_OK/native/mesh-excluded"
cat > "$LIC_RUST_WS_EXCLUDED_OK/native/Cargo.toml" <<'EOF'
[workspace]
members = ["mesh-codec"]
exclude = ["mesh-excluded"]
EOF
printf '[package]\nname = "mesh-codec"\nversion = "0.1.0"\nlicense = "MIT"\n' > "$LIC_RUST_WS_EXCLUDED_OK/native/mesh-codec/Cargo.toml"
printf '[package]\nname = "mesh-excluded"\nversion = "0.1.0"\nlicense = "Apache-2.0"\n' > "$LIC_RUST_WS_EXCLUDED_OK/native/mesh-excluded/Cargo.toml"
run_expect_pass "licenses: compliant excluded independent crate under native/ workspace passes" \
  env CARGO_DENY_BIN="$MOCK_BIN/cargo-deny" "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_WS_EXCLUDED_OK"

LIC_RUST_WS_NESTED_BAD="$TMP_DIR/lic-rust-ws-nested-bad"
mkdir -p "$LIC_RUST_WS_NESTED_BAD/native/crates/mesh-nested"
cat > "$LIC_RUST_WS_NESTED_BAD/native/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/*"]
EOF
cat > "$LIC_RUST_WS_NESTED_BAD/native/crates/mesh-nested/Cargo.toml" <<'EOF'
[workspace]
[package]
name = "mesh-nested"
version = "0.1.0"
license = "GPL-3.0-only"
EOF
run_expect_fail "licenses: independent nested [workspace] under native/ is audited and fails on GPL-3.0" \
  env CARGO_DENY_BIN="$MOCK_BIN/cargo-deny" "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_RUST_WS_NESTED_BAD"

echo "=== Summary: passed=$PASS_COUNT failed=$FAIL_COUNT ==="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
