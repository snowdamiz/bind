#!/usr/bin/env bash
# Runs infra/secrets/scripts/roundtrip-test.sh inside a clean Ubuntu 24.04 container
# with real systemd-creds (systemd 255), age, python3, and SHA-256-verified SOPS v3.13.3.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SECRETS_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

SOPS_VERSION="3.13.3"
SOPS_SHA256_AMD64="e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b"
SOPS_SHA256_ARM64="53b0abacd38ef1b12a66d6c100956691b9cefce018d91f81e73ddf7438b94d77"

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: docker is required to run the Ubuntu 24.04 container test." >&2
  exit 1
fi

docker run --rm \
  -v "${SECRETS_ROOT}:/work/infra/secrets:ro" \
  -e "SOPS_VERSION=${SOPS_VERSION}" \
  -e "SOPS_SHA256_AMD64=${SOPS_SHA256_AMD64}" \
  -e "SOPS_SHA256_ARM64=${SOPS_SHA256_ARM64}" \
  ubuntu:24.04 bash -c '
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends systemd age python3 ca-certificates curl >/dev/null

ARCH="$(dpkg --print-architecture)"
case "${ARCH}" in
  amd64) EXPECTED_SHA="${SOPS_SHA256_AMD64}" ;;
  arm64) EXPECTED_SHA="${SOPS_SHA256_ARM64}" ;;
  *) echo "Unsupported arch: ${ARCH}" >&2; exit 1 ;;
esac

SOPS_URL="https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.${ARCH}"
curl -fsSL "${SOPS_URL}" -o /usr/local/bin/sops
echo "${EXPECTED_SHA}  /usr/local/bin/sops" | sha256sum -c -
chmod 0755 /usr/local/bin/sops

/work/infra/secrets/scripts/roundtrip-test.sh
'
