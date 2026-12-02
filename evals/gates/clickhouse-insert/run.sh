#!/usr/bin/env bash
set -euo pipefail

gate_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$gate_dir/../../.." && pwd)
toolchain=${MESH_TOOLCHAIN_DIR:-$root/.build/toolchain}
mesh_compiler=${MESHC:-$toolchain/bin/meshc}
mesh_runtime=${MESH_RT_LIB_PATH:-$toolchain/lib/libmesh_rt.a}
image=clickhouse/clickhouse-server:26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7

# GNU timeout owns a process group for each command, including any compiler
# children. Do not depend on HTTP timeouts or the CI job timeout for cleanup.
timeout_cmd=$(command -v timeout || command -v gtimeout) || {
  echo 'FAIL ClickHouse insert gate requires GNU timeout (or gtimeout).' >&2
  exit 1
}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/bind-clickhouse-insert.XXXXXX")
container="bind-clickhouse-insert-${scratch##*.}"
container_attempted=0
active_pid=
# A signal may arrive during a redirected command. Preserve receipt output
# even when the EXIT trap runs inside that command's redirection.
exec 3>&1 4>&2

bounded() {
  local duration=$1 status=0
  shift
  "$timeout_cmd" --kill-after=5s "$duration" "$@" &
  active_pid=$!
  wait "$active_pid" || status=$?
  active_pid=
  return "$status"
}

# shellcheck disable=SC2329  # Called by the EXIT trap.
cleanup() {
  local status=$1
  trap - EXIT
  trap '' HUP INT TERM
  if [[ -n $active_pid ]]; then
    # Forward cancellation to timeout, which signals its command group.
    kill -TERM "$active_pid" 2>/dev/null || true
    wait "$active_pid" 2>/dev/null || true
    active_pid=
    if [[ -f $scratch/assertions.txt ]]; then
      cat "$scratch/assertions.txt"
    fi
  fi
  if ((container_attempted)); then
    # The name is known even if docker create failed or timed out before
    # returning its ID. Remove only this run's container and anonymous volumes.
    if ! bounded 30s docker rm --force --volumes "$container" >/dev/null; then
      printf 'FAIL could not confirm cleanup of container %s\n' "$container" >&2
      ((status != 0)) || status=1
    fi
  fi
  rm -rf -- "$scratch" || { ((status != 0)) || status=1; }
  printf 'Finished UTC %s\n' "$(date -u +%FT%TZ)"
  if ((status == 0)); then
    printf 'PASS ClickHouse insert gate (assertions and cleanup)\n'
  else
    printf 'FAIL ClickHouse insert gate (exit %s)\n' "$status" >&2
  fi
  exit "$status"
} >&3 2>&4
trap 'cleanup "$?"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

printf 'Started UTC %s\n' "$(date -u +%FT%TZ)"
printf 'Host %s\n' "$(uname -smr)"
printf 'Bind revision %s\n' "$(git -C "$root" rev-parse HEAD)"
printf 'ClickHouse image %s\n' "$image"
printf 'Gate source SHA-256:\n'
bounded 15s sha256sum "$gate_dir/main.mpl" "$gate_dir/keeper.xml" "$gate_dir/run.sh"

entry=$(git -C "$root" ls-tree HEAD -- vendor/mesh)
[[ $entry == '160000 commit '* ]] || {
  echo 'FAIL Bind must record vendor/mesh as a Git submodule.' >&2
  exit 1
}
mesh_pin=$(git -C "$root" rev-parse HEAD:vendor/mesh)
[[ ${MESH_REVISION:-$mesh_pin} == "$mesh_pin" ]] || {
  echo 'FAIL requested Mesh revision does not match the Bind gitlink.' >&2
  exit 1
}
printf 'Mesh revision %s\n' "$mesh_pin"
[[ -x $mesh_compiler && -f $mesh_runtime ]] || {
  printf 'FAIL missing source-built compiler or runtime: %s, %s\n' "$mesh_compiler" "$mesh_runtime" >&2
  exit 1
}
# The hosted toolchain artifact carries the pin and checksums of both binaries.
# Never certify an extracted artifact using a different compiler or runtime.
if [[ -n ${MESH_TOOLCHAIN_DIR:-} || -e $toolchain/SHA256SUMS || -e $toolchain/mesh-pin.txt ]]; then
  [[ -f $toolchain/SHA256SUMS && -f $toolchain/mesh-pin.txt &&
    $mesh_compiler -ef $toolchain/bin/meshc &&
    $mesh_runtime -ef $toolchain/lib/libmesh_rt.a &&
    $(cat "$toolchain/mesh-pin.txt") == "$mesh_pin" ]] || {
    echo 'FAIL toolchain artifact pin or selected compiler/runtime mismatch.' >&2
    exit 1
  }
  # A partial manifest cannot establish the provenance of the pair.
  awk '$2 == "bin/meshc" { compiler=1 }
       $2 == "lib/libmesh_rt.a" { runtime=1 }
       $2 == "mesh-pin.txt" { pin=1 }
       END { exit !(compiler && runtime && pin) }' "$toolchain/SHA256SUMS" || {
    echo 'FAIL incomplete toolchain checksum manifest.' >&2
    exit 1
  }
  # shellcheck disable=SC2016  # Expand positional argument in the child shell.
  bounded 60s bash -c 'cd -- "$1" && sha256sum -c SHA256SUMS' _ "$toolchain"
fi
# Explicit runtime path prevents silently linking another installed archive.
MESH_RT_LIB_PATH="$(cd -- "$(dirname -- "$mesh_runtime")" && pwd)/$(basename -- "$mesh_runtime")"
export MESH_RT_LIB_PATH
printf 'Compiler and runtime SHA-256:\n'
bounded 30s sha256sum "$mesh_compiler" "$MESH_RT_LIB_PATH"
bounded 15s "$mesh_compiler" --version >"$scratch/meshc-version.txt"
cat "$scratch/meshc-version.txt"
grep -Fq "(git $mesh_pin)" "$scratch/meshc-version.txt" || {
  echo 'FAIL compiler source does not match the Bind gitlink.' >&2
  exit 1
}
printf 'Build: meshc build main.mpl --opt-level 0 --output insert-gate\n'
bounded 180s "$mesh_compiler" build "$gate_dir/main.mpl" --opt-level 0 --output "$scratch/insert-gate"
printf 'Compiled gate SHA-256:\n'
bounded 15s sha256sum "$scratch/insert-gate"

bounded 15s docker version --format 'Docker client {{.Client.Version}}, server {{.Server.Version}}'
password=$(openssl rand -hex 24)
container_attempted=1
CLICKHOUSE_PASSWORD="$password" bounded 180s docker create \
  --name "$container" \
  --label bind.gate=clickhouse-insert \
  --publish 127.0.0.1::8123 \
  --env CLICKHOUSE_USER=bind_gate \
  --env CLICKHOUSE_PASSWORD \
  --env CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
  --mount "type=bind,source=$gate_dir/keeper.xml,target=/etc/clickhouse-server/config.d/bind-keeper.xml,readonly" \
  "$image" >"$scratch/container-id.txt"
printf 'Container %s (%s)\n' "$container" "$(cat "$scratch/container-id.txt")"
bounded 30s docker start "$container" >/dev/null
bounded 15s docker inspect --format 'Container image ID {{.Image}}' "$container"
bounded 15s docker port "$container" 8123/tcp >"$scratch/port.txt"
address=$(cat "$scratch/port.txt")
[[ $address =~ ^127\.0\.0\.1:[0-9]+$ ]] || {
  echo 'FAIL ClickHouse did not bind to an ephemeral IPv4 loopback port.' >&2
  exit 1
}
url="http://$address"

for ((attempt = 0; attempt < 60; attempt++)); do
  if bounded 3s curl --noproxy '*' --fail --silent --connect-timeout 1 --max-time 2 "$url/ping" >/dev/null; then
    # Keep the actual assertions in the compiled Mesh executable. Capture its
    # exit status even when it fails or times out, and preserve its evidence.
    status=0
    BIND_GATE_HTTP_URL="$url" BIND_GATE_PASSWORD="$password" \
      bounded 600s "$scratch/insert-gate" >"$scratch/assertions.txt" 2>&1 || status=$?
    cat "$scratch/assertions.txt"
    if ((status != 0)); then
      exit "$status"
    fi
    grep -Fxq 'PASS ClickHouse insert assertions' "$scratch/assertions.txt"
    exit 0
  fi
  sleep 1
done

printf 'FAIL ClickHouse did not become ready at %s\n' "$url" >&2
bounded 15s docker logs --tail 50 "$container" >&2 || true
exit 1
