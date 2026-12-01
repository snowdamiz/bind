#!/usr/bin/env bash
# Opt-in gate for a fresh disposable Ubuntu 24.04 systemd host only.
# Never run in the developer workspace or on an actual staging/production host.
set -euo pipefail
if [[ "${1:-}" != "--disposable-host" || $# != 1 || $EUID != 0 || "$(cat /proc/1/comm)" != systemd ]]; then
  echo "Requires explicit --disposable-host on a disposable root systemd VM." >&2
  exit 2
fi
for bin in age-keygen sops systemd-creds systemctl python3 groupadd groupdel useradd userdel; do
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
# Derive the recipient from the generated *synthetic* identity with age's
# supported conversion command; stderr wording is not an API.
recipient="$(age-keygen -y "$work/authorized.agekey")"
[[ "$recipient" =~ ^age1[0-9a-z]+$ ]] || { echo "Synthetic recipient derivation failed." >&2; exit 1; }
echo "PASS: disposable age identities generated"
# Check the checked-in generated drop-ins without opening environment documents.
python3 -B "$scripts/render-dropins.py" --check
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
  python3 -B "$root/tests/systemd_roundtrip.py" --disposable-host "$work" "$revision"
done
# Revert each complete host snapshot to the first synthetic values.
for host in gateway api; do
  python3 -B "$scripts/deliver-credentials.py" --host "$host" --rollback --credstore-dir "$work/$host"
done
python3 -B "$root/tests/systemd_roundtrip.py" --disposable-host "$work" rollback
echo "PASS: synthetic SOPS authorization, host/name bindings, generated systemd drop-ins, dedicated identities and rollback"
