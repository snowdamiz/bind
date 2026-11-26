#!/usr/bin/env bash
# End-to-end round-trip verification for Bind SOPS + age + systemd credentials delivery (T0.4.4).
# Uses ONLY freshly generated ephemeral test keys inside a temporary directory.
# Never reads, writes, or mutates real secrets or staging/production state.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SECRETS_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
MANIFEST="${SECRETS_ROOT}/manifest.json"

for bin in age-keygen sops systemd-creds python3; do
  if ! command -v "${bin}" >/dev/null 2>&1; then
    echo "ERROR: required tool '${bin}' not found in PATH." >&2
    echo "Hint: run infra/secrets/scripts/run-roundtrip-docker.sh to execute inside Ubuntu 24.04." >&2
    exit 1
  fi
done

TMPDIR_ROOT="$(mktemp -d)"
cleanup() {
  rm -rf "${TMPDIR_ROOT}"
}
trap cleanup EXIT
chmod 0700 "${TMPDIR_ROOT}"

echo "==> Tool versions"
echo "    sops: $(sops --version | head -n 1)"
echo "    age-keygen: $(age-keygen --version 2>&1 || age --version 2>&1 || true)"
echo "    systemd-creds: $(systemd-creds --version | head -n 1)"
echo "    python3: $(python3 --version)"

echo "==> 1. Running repository audit and drop-in parity check"
python3 "${SCRIPT_DIR}/audit-secrets.py" --manifest "${MANIFEST}" --secrets-root "${SECRETS_ROOT}"

echo "==> 2. Ensuring host credential key exists for systemd-creds (ephemeral/container safe)"
if [ ! -r /var/lib/systemd/credential.secret ]; then
  systemd-creds setup
fi

echo "==> 3. Generating ephemeral test age keypairs (authorized + unauthorized)"
AGE_KEY_OK="${TMPDIR_ROOT}/ephemeral-authorized.agekey"
AGE_KEY_WRONG="${TMPDIR_ROOT}/ephemeral-unauthorized.agekey"
age-keygen -o "${AGE_KEY_OK}" 2>"${TMPDIR_ROOT}/keygen-ok.err"
age-keygen -o "${AGE_KEY_WRONG}" 2>"${TMPDIR_ROOT}/keygen-wrong.err"
chmod 0600 "${AGE_KEY_OK}" "${AGE_KEY_WRONG}"

AGE_PUB_OK="$(grep -E '^# public key: age1' "${AGE_KEY_OK}" | awk '{print $NF}')"
if [ -z "${AGE_PUB_OK}" ]; then
  echo "ERROR: failed to extract ephemeral public key" >&2
  exit 1
fi
echo "    ephemeral public key: ${AGE_PUB_OK}"

SOPS_CFG="${TMPDIR_ROOT}/.sops.yaml"
cat > "${SOPS_CFG}" <<EOF
creation_rules:
  - path_regex: \.sops\.yaml$
    age: >-
      ${AGE_PUB_OK}
EOF

echo "==> 4. Building synthetic test payload covering every manifest credential"
PLAIN_YAML="${TMPDIR_ROOT}/ephemeral-test.plain.yaml"
EXPECTED_JSON="${TMPDIR_ROOT}/ephemeral-expected.json"
SOPS_FILE="${TMPDIR_ROOT}/ephemeral-test.sops.yaml"

python3 - "${MANIFEST}" "${PLAIN_YAML}" "${EXPECTED_JSON}" <<'PY'
import base64
import json
import sys
from pathlib import Path

manifest_path, plain_yaml_path, expected_json_path = map(Path, sys.argv[1:4])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

# Build deterministic synthetic test values (never real secrets) covering special chars + multiline PEM-like blocks.
tree: dict = {}
expected_by_unit: dict[str, dict[str, str]] = {}
all_values: list[str] = []

def set_path(root: dict, dot_path: str, val: str) -> None:
    parts = dot_path.split(".")
    cur = root
    for p in parts[:-1]:
        cur = cur.setdefault(p, {})
    cur[parts[-1]] = val

path_values: dict[str, str] = {}
idx = 0
for unit_key, spec in manifest["units"].items():
    expected_by_unit[unit_key] = {}
    for cred in spec["credentials"]:
        sops_path = cred["sops_path"]
        if sops_path not in path_values:
            idx += 1
            fmt = cred.get("format", "string")
            if fmt == "pem":
                # Synthetic multi-line block with trailing newline to verify multiline preservation.
                val = (
                    f"SYNTHETIC-TEST-PEM-HEADER-{idx}\n"
                    f"MIIE-ephemeral-line-1-{unit_key}-{cred['name']}-$/'%\"\\\n"
                    f"MIIE-ephemeral-line-2-not-a-real-key-{idx}\n"
                    f"SYNTHETIC-TEST-PEM-FOOTER-{idx}\n"
                )
            elif fmt == "base64_32b":
                raw = bytes((idx + i) % 256 for i in range(32))
                val = base64.b64encode(raw).decode("ascii")
            else:
                val = f"ephemeral-val-{idx}-{cred['name']}-special-$!'\"%\\#end"
            path_values[sops_path] = val
            set_path(tree, sops_path, val)
            all_values.append(val)
        expected_by_unit[unit_key][cred["name"]] = path_values[sops_path]

def emit_yaml(obj: dict, indent: int = 0) -> list[str]:
    lines: list[str] = []
    pad = " " * indent
    for k, v in obj.items():
        if isinstance(v, dict):
            lines.append(f"{pad}{k}:")
            lines.extend(emit_yaml(v, indent + 2))
        else:
            if "\n" in v:
                lines.append(f"{pad}{k}: |")
                for sub in v.rstrip("\n").split("\n"):
                    lines.append(f"{pad}  {sub}")
            else:
                escaped = v.replace("\\", "\\\\").replace('"', '\\"')
                lines.append(f'{pad}{k}: "{escaped}"')
    return lines

plain_yaml_path.write_text("\n".join(emit_yaml(tree)) + "\n", encoding="utf-8")
expected_json_path.write_text(
    json.dumps({"by_unit": expected_by_unit, "all_values": all_values}, indent=2),
    encoding="utf-8",
)
PY

echo "==> 5. Encrypting synthetic payload with SOPS + ephemeral age key"
sops --config "${SOPS_CFG}" \
  --encrypt \
  --filename-override "${SOPS_FILE}" \
  --input-type yaml \
  --output-type yaml \
  "${PLAIN_YAML}" > "${SOPS_FILE}"

# Immediately destroy the temporary plaintext YAML so only ciphertext remains.
rm -f "${PLAIN_YAML}"

echo "==> 6. Verifying SOPS ciphertext leaks zero plaintext values"
python3 - "${SOPS_FILE}" "${EXPECTED_JSON}" <<'PY'
import json
import sys
from pathlib import Path

ciphertext = Path(sys.argv[1]).read_text(encoding="utf-8")
expected = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))

if "sops:" not in ciphertext or "recipient: age1" not in ciphertext or "mac: ENC[AES256_GCM," not in ciphertext:
    raise SystemExit("ERROR: SOPS file missing expected age/MAC metadata")

for val in expected["all_values"]:
    first_line = val.splitlines()[0]
    if first_line in ciphertext:
        raise SystemExit(f"ERROR: plaintext value leaked into SOPS ciphertext: {first_line!r}")

print(f"    OK: {len(expected['all_values'])} secret values confirmed absent from SOPS ciphertext.")
PY

echo "==> 7. Negative SOPS tests (wrong age key + tampered ciphertext)"
if SOPS_AGE_KEY_FILE="${AGE_KEY_WRONG}" sops --config "${SOPS_CFG}" --decrypt "${SOPS_FILE}" >/dev/null 2>&1; then
  echo "ERROR: sops decrypt unexpectedly succeeded with unauthorized age key!" >&2
  exit 1
fi
echo "    OK: unauthorized age key rejected."

TAMPERED_SOPS="${TMPDIR_ROOT}/tampered.sops.yaml"
python3 - "${SOPS_FILE}" "${TAMPERED_SOPS}" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
# Flip one character inside the first encrypted data payload.
def flip(match: re.Match) -> str:
    prefix, b64, suffix = match.group(1), match.group(2), match.group(3)
    ch = "A" if b64[0] != "A" else "B"
    return prefix + ch + b64[1:] + suffix

tampered, count = re.subn(r"(ENC\[AES256_GCM,data:)([A-Za-z0-9+/=]+)(,iv:)", flip, text, count=1)
if count != 1:
    raise SystemExit("ERROR: failed to locate ciphertext payload to tamper")
Path(sys.argv[2]).write_text(tampered, encoding="utf-8")
PY

if SOPS_AGE_KEY_FILE="${AGE_KEY_OK}" sops --config "${SOPS_CFG}" --decrypt "${TAMPERED_SOPS}" >/dev/null 2>&1; then
  echo "ERROR: sops decrypt unexpectedly accepted tampered ciphertext!" >&2
  exit 1
fi
echo "    OK: tampered SOPS ciphertext rejected."

echo "==> 8. Testing deliver-credentials.py --dry-run"
python3 "${SCRIPT_DIR}/deliver-credentials.py" \
  --manifest "${MANIFEST}" \
  --sops-config "${SOPS_CFG}" \
  --sops-file "${SOPS_FILE}" \
  --sops-age-key-file "${AGE_KEY_OK}" \
  --all \
  --dry-run

echo "==> 9. Mode A delivery (--sops-file -> systemd-creds encrypt --with-key=host)"
CREDSTORE_A="${TMPDIR_ROOT}/credstore-mode-a"
DROPINS_A="${TMPDIR_ROOT}/systemd-mode-a"
python3 "${SCRIPT_DIR}/deliver-credentials.py" \
  --manifest "${MANIFEST}" \
  --sops-config "${SOPS_CFG}" \
  --sops-file "${SOPS_FILE}" \
  --sops-age-key-file "${AGE_KEY_OK}" \
  --all \
  --credstore-dir "${CREDSTORE_A}" \
  --dropin-dir "${DROPINS_A}" \
  --with-key host \
  --prune

echo "==> 10. Verifying Mode A permissions, ciphertext at rest, sandbox isolation, and systemd-creds round-trip"
python3 - "${MANIFEST}" "${EXPECTED_JSON}" "${CREDSTORE_A}" <<'PY'
import json
import stat
import subprocess
import sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
expected = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
credstore = Path(sys.argv[3])

root_mode = stat.S_IMODE(credstore.stat().st_mode)
assert root_mode == 0o700, f"Expected credstore root 0700, got {oct(root_mode)}"

total_verified = 0
for unit_key, creds in expected["by_unit"].items():
    unit_dir = credstore / unit_key
    dir_mode = stat.S_IMODE(unit_dir.stat().st_mode)
    assert dir_mode == 0o700, f"Expected {unit_dir} mode 0700, got {oct(dir_mode)}"

    actual_files = sorted(p.name for p in unit_dir.iterdir() if p.is_file())
    expected_files = sorted(f"{name}.cred" for name in creds.keys())
    assert actual_files == expected_files, (
        f"Unit {unit_key} cred files mismatch: actual={actual_files} expected={expected_files}"
    )

    if unit_key == "bind-worker-sandbox":
        assert actual_files == ["postgres_password.cred"], (
            f"bind-worker-sandbox isolation violated: {actual_files}"
        )

    for cred_name, expected_val in creds.items():
        cred_path = unit_dir / f"{cred_name}.cred"
        file_mode = stat.S_IMODE(cred_path.stat().st_mode)
        assert file_mode == 0o400, f"Expected {cred_path} mode 0400, got {oct(file_mode)}"

        raw_bytes = cred_path.read_bytes()
        assert expected_val.splitlines()[0].encode("utf-8") not in raw_bytes, (
            f"Plaintext leaked into encrypted systemd credential {cred_path}"
        )

        # Round-trip decrypt with exact credential name.
        proc = subprocess.run(
            ["systemd-creds", "decrypt", f"--name={cred_name}", str(cred_path), "-"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        assert proc.returncode == 0, (
            f"systemd-creds decrypt failed for {cred_path}: {proc.stderr.decode()}"
        )
        decrypted = proc.stdout.decode("utf-8")
        assert decrypted == expected_val, (
            f"Round-trip mismatch for {unit_key}/{cred_name}"
        )
        total_verified += 1

# Negative test: systemd-creds decrypt with wrong credential name MUST fail.
sample_cred = credstore / "bind-worker" / "github_app_private_key_pem.cred"
bad_proc = subprocess.run(
    ["systemd-creds", "decrypt", "--name=wrong_credential_name", str(sample_cred), "-"],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    check=False,
)
assert bad_proc.returncode != 0, "systemd-creds decrypt unexpectedly succeeded with wrong --name!"

print(f"    OK: verified {total_verified} encrypted .cred files across {len(expected['by_unit'])} units.")
print("    OK: bind-worker-sandbox strictly isolated to postgres_password.cred only.")
print("    OK: wrong credential --name rejected by systemd-creds decrypt.")
PY

echo "==> 11. Auditing Mode A generated drop-ins"
python3 "${SCRIPT_DIR}/audit-secrets.py" \
  --manifest "${MANIFEST}" \
  --systemd-only \
  --systemd-dir "${DROPINS_A}" \
  --credstore-root "${CREDSTORE_A}"

echo "==> 12. Mode B delivery (control-node sops decrypt piped via stdin -> target host has no age key)"
CREDSTORE_B="${TMPDIR_ROOT}/credstore-mode-b"
mkdir -p "${CREDSTORE_B}/bind-worker-sandbox"
chmod 0700 "${CREDSTORE_B}" "${CREDSTORE_B}/bind-worker-sandbox"
# Seed a stale credential file to verify --prune removes it.
printf "stale" > "${CREDSTORE_B}/bind-worker-sandbox/stale_old.cred"

SOPS_AGE_KEY_FILE="${AGE_KEY_OK}" \
  sops --config "${SOPS_CFG}" --decrypt --output-type json "${SOPS_FILE}" \
  | python3 "${SCRIPT_DIR}/deliver-credentials.py" \
      --manifest "${MANIFEST}" \
      --from-stdin-json \
      --all \
      --credstore-dir "${CREDSTORE_B}" \
      --with-key host \
      --prune

if [ -e "${CREDSTORE_B}/bind-worker-sandbox/stale_old.cred" ]; then
  echo "ERROR: --prune failed to remove stale credential file" >&2
  exit 1
fi
echo "    OK: Mode B stdin pipe delivery and --prune succeeded without age key on receiver."

echo "==> 13. Simulating systemd CREDENTIALS_DIRECTORY runtime read with clean environment (zero secret env vars)"
MOCK_CREDS_DIR="${TMPDIR_ROOT}/runtime-credentials-dir"
mkdir -p "${MOCK_CREDS_DIR}"
chmod 0700 "${MOCK_CREDS_DIR}"
systemd-creds decrypt --name=github_app_private_key_pem \
  "${CREDSTORE_B}/bind-worker/github_app_private_key_pem.cred" \
  "${MOCK_CREDS_DIR}/github_app_private_key_pem"
chmod 0400 "${MOCK_CREDS_DIR}/github_app_private_key_pem"

# Launch child process with `env -i` (completely empty environment except PATH & CREDENTIALS_DIRECTORY;
# Python 3 may inject LC_CTYPE for PEP 538 UTF-8 coercion).
env -i PATH="${PATH}" CREDENTIALS_DIRECTORY="${MOCK_CREDS_DIR}" \
  python3 - "${EXPECTED_JSON}" <<'PY'
import json
import os
import sys
from pathlib import Path

env_keys = set(os.environ.keys())
assert "CREDENTIALS_DIRECTORY" in env_keys, "Missing CREDENTIALS_DIRECTORY"
unexpected = env_keys - {"PATH", "CREDENTIALS_DIRECTORY", "LC_CTYPE"}
assert not unexpected, f"Unexpected env vars: {unexpected}"

creds_dir = Path(os.environ["CREDENTIALS_DIRECTORY"])
actual = (creds_dir / "github_app_private_key_pem").read_text(encoding="utf-8")
expected = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["by_unit"]["bind-worker"]["github_app_private_key_pem"]
assert actual == expected, "Runtime CREDENTIALS_DIRECTORY read did not match original secret"
print("    OK: process read multi-line credential from $CREDENTIALS_DIRECTORY with zero secret env vars.")
PY

echo "==> 14. Negative audit tests (reject EnvironmentFile=, secret Environment=, unencrypted LoadCredential=, sandbox leak)"
run_negative_audit() {
  local label="$1"
  local rel_path="$2"
  local content="$3"
  local bad_dir="${TMPDIR_ROOT}/neg-${label}"
  mkdir -p "${bad_dir}/$(dirname "${rel_path}")"
  printf "%s\n" "${content}" > "${bad_dir}/${rel_path}"
  if python3 "${SCRIPT_DIR}/audit-secrets.py" --manifest "${MANIFEST}" --systemd-only --systemd-dir "${bad_dir}" >/dev/null 2>&1; then
    echo "ERROR: negative audit '${label}' unexpectedly PASSED!" >&2
    exit 1
  fi
  echo "    OK: negative audit '${label}' correctly rejected."
}

run_negative_audit "envfile" "bind-api@.service.d/99-bad.conf" $'[Service]\nEnvironmentFile=/etc/bind/secrets.env'
run_negative_audit "envsecret" "bind-api@.service.d/99-bad.conf" $'[Service]\nEnvironment=OPENROUTER_API_KEY=not-allowed'
run_negative_audit "plaincred" "bind-api@.service.d/99-bad.conf" $'[Service]\nLoadCredential=postgres_password:/etc/credstore/plain'
run_negative_audit "sandboxleak" "bind-worker-sandbox.service.d/20-credentials.conf" $'[Service]\nLoadCredentialEncrypted=postgres_password:/etc/credstore.encrypted/bind-worker-sandbox/postgres_password.cred\nLoadCredentialEncrypted=github_app_private_key_pem:/etc/credstore.encrypted/bind-worker/github_app_private_key_pem.cred'

echo "==> PASS: All T0.4.4 SOPS + age + systemd credentials round-trip checks succeeded."
