#!/usr/bin/env bash
# Opt-in gate for a fresh disposable Ubuntu 24.04 systemd host only.
# Never run in the developer workspace or on an actual staging/production host.
set -euo pipefail
if [[ "${1:-}" != "--disposable-host" || $# != 1 || $EUID != 0 || "$(cat /proc/1/comm)" != systemd ]]; then
  echo "Requires explicit --disposable-host on a disposable root systemd VM." >&2
  exit 2
fi
for bin in age-keygen sops systemd-creds systemd-run python3; do
  command -v "$bin" >/dev/null || { echo "Missing gate prerequisite: $bin" >&2; exit 2; }
done
umask 077
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scripts="$root/scripts"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -m 0700 "$work/home"
# A credential host key is created only on this explicitly disposable VM.
systemd-creds setup >/dev/null
age-keygen -o "$work/authorized.agekey" 2>"$work/keygen.log"
age-keygen -o "$work/unauthorized.agekey" 2>"$work/wrong-keygen.log"
recipient="$(awk '/^# public key: / { print $NF }' "$work/keygen.log")"
[[ "$recipient" == age1* ]]
python3 -B "$scripts/audit-secrets.py"
python3 -B -m unittest discover -s "$root/tests"
for revision in first second; do
  # Only generated synthetic values, never an environment document from the repo.
  python3 -B - "$root" "$work" "$revision" <<'PY'
import json, sys
from pathlib import Path
root, work = map(Path, sys.argv[1:3])
sys.path.insert(0, str(root / "tests"))
from test_contract import map_shape, synthetic, shape, load_manifest
manifest = load_manifest()
(work / f"{sys.argv[3]}.plain.json").write_text(json.dumps(
    map_shape(shape(manifest), lambda c: synthetic(c, sys.argv[3]))))
PY
  env -i PATH="$PATH" HOME="$work/home" sops --encrypt --age "$recipient" \
    --input-type json --output-type json "$work/$revision.plain.json" > "$work/$revision.sops.json"
  for host in gateway api; do
    if [[ "$revision" == first ]]; then
      if python3 -B "$scripts/deliver-credentials.py" --host "$host" --prepare --dry-run \
          --sops-file "$work/$revision.sops.json" --sops-age-key-file "$work/unauthorized.agekey"; then
        echo "Unauthorized synthetic key was accepted" >&2; exit 1
      fi
    fi
    python3 -B "$scripts/deliver-credentials.py" --host "$host" --prepare \
      --sops-file "$work/$revision.sops.json" --sops-age-key-file "$work/authorized.agekey" |
      python3 -B "$scripts/deliver-credentials.py" --host "$host" --from-stdin-json \
        --credstore-dir "$work/$host"
  done
done
# Revert each complete host snapshot to the first synthetic values.
for host in gateway api; do
  python3 -B "$scripts/deliver-credentials.py" --host "$host" --rollback --credstore-dir "$work/$host"
done
# On the real service manager, each transient non-root unit sees exactly its own
# manifest filenames and their first-revision bytes; never print those bytes.
python3 -B - "$root" "$work" <<'PY'
import hashlib, json, subprocess, sys
from pathlib import Path
root, work = map(Path, sys.argv[1:])
sys.path.insert(0, str(root / "scripts"))
from secret_contract import HOSTS, load_manifest, select_host
manifest = load_manifest()
source = json.loads((work / "first.plain.json").read_text())
check = """
import hashlib, json, os, sys
from pathlib import Path
directory = Path(os.environ['CREDENTIALS_DIRECTORY'])
expected = json.loads(sys.argv[1])
assert {p.name for p in directory.iterdir()} == set(expected)
for name, digest in expected.items():
    assert hashlib.sha256((directory / name).read_bytes()).hexdigest() == digest
assert not os.access(sys.argv[2], os.R_OK)
"""
for host in HOSTS:
    for unit, values in select_host(source, manifest, host)["units"].items():
        active = work / host / "bind-current" / unit
        expected = {name: hashlib.sha256(value.encode()).hexdigest() for name, value in values.items()}
        cmd = ["systemd-run", "--wait", "--collect", "--pipe", "--property=User=nobody"]
        for name in values:
            path = active / f"{name}.cred"
            cmd.append(f"--property=LoadCredentialEncrypted={name}:{path}")
            decoded = subprocess.run(["systemd-creds", "decrypt", f"--name={name}", str(path), "-"],
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True)
            assert hashlib.sha256(decoded.stdout).hexdigest() == expected[name]
            wrong = subprocess.run(["systemd-creds", "decrypt", "--name=wrong_name", str(path), "-"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            assert wrong.returncode != 0
        subprocess.run(cmd + ["/usr/bin/python3", "-I", "-c", check, json.dumps(expected), str(active)],
                       check=True)
print("PASS: synthetic SOPS authorization, host/name bindings, real systemd credential visibility and rollback")
PY
