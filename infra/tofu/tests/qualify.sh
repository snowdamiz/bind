#!/usr/bin/env bash
# Credential-free qualification on a disposable Linux worker with OpenTofu.
# validate downloads only the locked providers; firewall requires nftables
# and permission to open a fresh network namespace. Neither mode applies.
set -euo pipefail
umask 077

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
mode=${1:-validate}
if [[ $mode != validate && $mode != firewall ]]; then
    echo "Usage: bash tests/qualify.sh {validate|firewall}" >&2
    exit 2
fi

command -v tofu >/dev/null || { echo "OpenTofu is required" >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/home" "$scratch/root"
touch "$scratch/qualification.tfrc"

# Start with an empty HOME/environment, no credentials, backend, overrides,
# user CLI config, TF_CLI_ARGS, live variables, state or TF_ENCRYPTION.
tofu_cli() {
    env -i PATH="$PATH" HOME="$scratch/home" TF_CLI_CONFIG_FILE="$scratch/qualification.tfrc" \
        TF_VAR_state_passphrase="disposable-validation-only-never-a-live-key" \
        tofu "$@"
}

if [[ $mode == validate ]]; then
    cp "$root/"{versions,variables,network,firewall,dns,outputs,r2}.tf "$root/.terraform.lock.hcl" "$scratch/root/"
    mkdir "$scratch/root/templates"
    cp "$root/templates/staging.nft.tftpl" "$scratch/root/templates/"
    tofu_cli version
    tofu_cli -chdir="$scratch/root" fmt -check -recursive
    tofu_cli -chdir="$scratch/root" init -backend=false -input=false -lockfile=readonly
    tofu_cli -chdir="$scratch/root" validate
    cmp "$root/.terraform.lock.hcl" "$scratch/root/.terraform.lock.hcl"
    echo "Pinned provider validation passed (no live state or API access)"
    exit 0
fi

command -v nft >/dev/null || { echo "nftables is required" >&2; exit 1; }
command -v unshare >/dev/null || { echo "unshare is required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
nft --version
mkdir "$scratch/render"
cp "$root/templates/staging.nft.tftpl" "$scratch/render/"

# Use the actual template and OpenTofu's templatefile evaluator. Fixtures
# deliberately use documentation IPs, not live Cloudflare/admin ranges.
for role in gateway api; do
    ROLE="$role" python3 -B - <<'PY' > "$scratch/render/fixture.json"
import json
import os

gateway = os.environ["ROLE"] == "gateway"
print(json.dumps({
    "public_interface": "ens3",
    "private_interface": "ens4",
    "wg_interface": "wg0",
    "private_ip": "10.42.0.10" if gateway else "10.42.0.11",
    "peer_ip": "10.42.0.11" if gateway else "10.42.0.10",
    "peer_tcp_ports": [] if gateway else ["5432", "8443"],
    "cloudflare_ipv4": ["192.0.2.0/25", "198.51.100.0/24"],
    "cloudflare_ipv6": ["2001:db8:1::/48", "2001:db8:2::/48"],
    "admin_ipv4": ["203.0.113.1/32"],
}))
PY
    printf '%s\n' 'base64encode(templatefile("staging.nft.tftpl", jsondecode(file("fixture.json"))))' |
        tofu_cli -chdir="$scratch/render" console -no-color |
        python3 -B -c 'import base64,json,sys; sys.stdout.buffer.write(base64.b64decode(json.load(sys.stdin), validate=True))' \
        > "$scratch/$role.nft"
    # Check only, inside a new network namespace on the disposable worker.
    # Missing namespace/nft capability is a failed qualification, not a skip.
    unshare --net -- nft -c -f "$scratch/$role.nft"
    echo "$role: rendered firewall passed nft -c in a fresh network namespace"
done
