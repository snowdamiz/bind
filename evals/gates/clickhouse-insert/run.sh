#!/usr/bin/env bash
set -euo pipefail

gate_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
mesh_compiler=${MESHC:-meshc}
image=clickhouse/clickhouse-server:26.3.72.6
scratch=$(mktemp -d "${TMPDIR:-/tmp}/bind-clickhouse-insert.XXXXXX")
container=

# shellcheck disable=SC2329  # Called by the EXIT trap.
cleanup() {
  local status=$1
  if [[ -n $container ]]; then
    docker rm --force --volumes "$container" >/dev/null || status=1
  fi
  rm -rf -- "$scratch" || status=1
  exit "$status"
}
trap 'cleanup "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf 'Host %s\n' "$(uname -sm)"
"$mesh_compiler" --version
"$mesh_compiler" build "$gate_dir" --output "$scratch/insert-gate"

password=$(openssl rand -hex 24)
container=$(CLICKHOUSE_PASSWORD="$password" docker create \
  --label bind.gate=clickhouse-insert \
  --publish 127.0.0.1::8123 \
  --env CLICKHOUSE_USER=bind_gate \
  --env CLICKHOUSE_PASSWORD \
  --env CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
  --mount "type=bind,source=$gate_dir/keeper.xml,target=/etc/clickhouse-server/config.d/bind-keeper.xml,readonly" \
  "$image")
docker start "$container" >/dev/null
url="http://$(docker port "$container" 8123/tcp)"

for ((attempt = 0; attempt < 60; attempt++)); do
  if curl --noproxy '*' --fail --silent --connect-timeout 1 --max-time 2 "$url/ping" >/dev/null; then
    BIND_GATE_HTTP_URL="$url" BIND_GATE_PASSWORD="$password" "$scratch/insert-gate"
    exit 0
  fi
  sleep 1
done

printf 'FAIL ClickHouse did not become ready at %s\n' "$url" >&2
docker logs --tail 50 "$container" >&2
exit 1
