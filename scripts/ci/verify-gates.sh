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
if gh_out="$("$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GH" --config "$REPO_ROOT/.gitleaks.toml" 2>&1)"; then
  echo "FAIL (expected FAIL, got exit 0): secrets: seeded GitHub PAT fails build" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
elif printf '%s\n' "$gh_out" | grep -qF "$GH_FULL"; then
  echo "FAIL (secret leaked unredacted in output): secrets: seeded GitHub PAT redaction" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
else
  echo "PASS (failed as expected, redacted): secrets: seeded GitHub PAT fails build"
  PASS_COUNT=$((PASS_COUNT + 1))
fi

# 1b. Seeded OpenRouter API key (custom .gitleaks.toml rule)
SECRET_OR="$TMP_DIR/secret-or"
mkdir -p "$SECRET_OR"
OR_PREFIX="sk-or-v1-"
OR_HEX="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
printf 'OPENROUTER_KEY=%s%s\n' "$OR_PREFIX" "$OR_HEX" > "$SECRET_OR/leaked.env"
run_expect_fail "secrets: seeded OpenRouter API key fails build" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_OR" --config "$REPO_ROOT/.gitleaks.toml"

# 1c. Seeded Bind ingest key (custom .gitleaks.toml rule)
SECRET_BIND="$TMP_DIR/secret-bind"
mkdir -p "$SECRET_BIND"
BIND_PREFIX="bind_live_"
BIND_BODY="9xKmP4qR7sT2vW5yZ8aB1cD3eF6gH0jL"
printf 'BIND_KEY=%s%s\n' "$BIND_PREFIX" "$BIND_BODY" > "$SECRET_BIND/leaked.env"
run_expect_fail "secrets: seeded Bind ingest key fails build" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_BIND" --config "$REPO_ROOT/.gitleaks.toml"

for bind_prefix in bpk_ bsk_; do
  bind_key_fixture="$TMP_DIR/secret-$bind_prefix"
  mkdir -p "$bind_key_fixture"
  printf '%s%s_%s\n' "$bind_prefix" "AbCd0123" \
    "9xKmP4qR7sT2vW5yZ8aB1cD3eF6gH0jL3m1N5o7P9qR" > "$bind_key_fixture/leaked.txt"
  run_expect_fail "secrets: seeded ${bind_prefix} ingest key fails build" \
    "$SCRIPT_DIR/gate-secrets.sh" --root "$bind_key_fixture" --config "$REPO_ROOT/.gitleaks.toml"
done

# 1d. Seeded secret committed in git history (removed in HEAD, still caught by --git)
SECRET_GIT="$TMP_DIR/secret-git"
mkdir -p "$SECRET_GIT"
git -C "$SECRET_GIT" init -q
git -C "$SECRET_GIT" config user.email "ci-verify@bind.local"
git -C "$SECRET_GIT" config user.name "Bind CI Verify"
printf 'token = "%s"\n' "$GH_FULL" > "$SECRET_GIT/app.env"
git -C "$SECRET_GIT" add app.env
git -C "$SECRET_GIT" commit -q -m "seed secret"
printf 'token = "placeholder"\n' > "$SECRET_GIT/app.env"
git -C "$SECRET_GIT" add app.env
git -C "$SECRET_GIT" commit -q -m "remove secret from HEAD"
run_expect_pass "secrets: working tree clean after removal" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml"
run_expect_fail "secrets: seeded secret in git history still fails --git scan" \
  "$SCRIPT_DIR/gate-secrets.sh" --root "$SECRET_GIT" --config "$REPO_ROOT/.gitleaks.toml" --git

# 1e. Upstream vendor/mesh/ allowlist prevents false positives on submodule fixtures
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
run_expect_pass "mesh: repo without Mesh files skips cleanly" \
  "$SCRIPT_DIR/gate-mesh.sh" --root "$EMPTY_REPO"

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

# 2a. Only vendor/mesh/*.mpl exists -> ignored (0 Bind-owned files)
MESH_VENDOR_ONLY="$TMP_DIR/mesh-vendor-only"
mkdir -p "$MESH_VENDOR_ONLY/vendor/mesh/tests"
printf 'UNFORMATTED if x == true do end\n' > "$MESH_VENDOR_ONLY/vendor/mesh/tests/bad.mpl"
run_expect_pass "mesh: vendor/mesh/*.mpl is excluded" \
  env MESHC_BIN="$MOCK_BIN/meshc" "$SCRIPT_DIR/gate-mesh.sh" --root "$MESH_VENDOR_ONLY"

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
    "": {"name": "bind-web", "version": "0.0.1"},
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

# 4g. Prohibited non-commercial/research dataset under evals/ (section 17 / risk B9) -> fail
LIC_EVAL_BAD="$TMP_DIR/lic-eval-bad"
mkdir -p "$LIC_EVAL_BAD/evals/fixtures"
printf '{}\n' > "$LIC_EVAL_BAD/evals/fixtures/loghub-2.0-sample.json"
run_expect_fail "licenses: prohibited Loghub-2.0 fixture under evals/ fails gate (B9)" \
  "$SCRIPT_DIR/gate-licenses.sh" --root "$LIC_EVAL_BAD"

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

echo "=== Summary: passed=$PASS_COUNT failed=$FAIL_COUNT ==="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
