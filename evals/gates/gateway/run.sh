#!/usr/bin/env bash
set -euo pipefail

gate=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$gate/../../.." && pwd)
source=$(cd "${MESH_SOURCE:-$repo/vendor/mesh}" && pwd)
pin=$(git -C "$repo" rev-parse HEAD:vendor/mesh)
profile=${MESH_PROFILE:-release}
workers=${GATE_MESH_WORKERS:-4}
image=envoyproxy/envoy@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed

if [[ "$(git -C "$source" rev-parse HEAD)" != "$pin" || -n "$(git -C "$source" status --porcelain)" ]]; then
  echo "Expected clean Mesh source at $pin. Set MESH_SOURCE to that checkout." >&2
  exit 1
fi
if [[ "$profile" != release && "$profile" != debug ]]; then
  echo "MESH_PROFILE must be release or debug." >&2
  exit 1
fi
if [[ ! "$workers" =~ ^([1-9]|1[0-6])$ ]]; then
  echo "GATE_MESH_WORKERS must be between 1 and 16." >&2
  exit 1
fi
target=${CARGO_TARGET_DIR:-$source/target}
compiler="$target/$profile/meshc"
runtime="$target/$profile/libmesh_rt.a"
if [[ ! -x "$compiler" || ! -f "$runtime" ]]; then
  echo "Build meshc and mesh-rt from the pinned source before running this gate." >&2
  exit 1
fi
if [[ ! -f "$repo/native/mesh-codec/mesh.toml" ]]; then
  echo "Build the T1.2.1 codec with native/mesh-codec/build-native.sh first." >&2
  exit 1
fi
docker_socket=$(docker context inspect --format '{{.Endpoints.docker.Host}}')
if [[ "$docker_socket" != unix:///* || ! -S "${docker_socket#unix://}" ]]; then
  echo "Use a local Docker context with a Unix socket." >&2
  exit 1
fi
unset DOCKER_CONTEXT DOCKER_HOST
docker=(docker --host "$docker_socket")
if ! "${docker[@]}" image inspect "$image" > /dev/null; then
  echo "Provision the pinned Envoy image first: docker pull $image" >&2
  exit 1
fi

mkdir -p "$repo/.build"
work=$(mktemp -d "$repo/.build/gateway.XXXXXXXX")
container="bind-gateway-gate-${work##*.}"
container_started=false
mesh_pid=
load_pid=
# shellcheck disable=SC2329
cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$load_pid" ]]; then
    kill "$load_pid" 2>/dev/null || true
    wait "$load_pid" 2>/dev/null || true
  fi
  if [[ -n "$mesh_pid" ]]; then
    kill -TERM "$mesh_pid" 2>/dev/null || true
    for ((attempt = 0; attempt < 80; attempt++)); do
      kill -0 "$mesh_pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL "$mesh_pid" 2>/dev/null || true
    wait "$mesh_pid" 2>/dev/null || true
  fi
  if [[ "$container_started" == true ]]; then
    "${docker[@]}" logs "$container" > "$work/envoy.log" 2>&1 || true
    "${docker[@]}" rm -f "$container" > /dev/null || status=1
  fi
  echo "Gateway gate output: $work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Gateway gate output: $work"
{
  uname -smr
  uptime
  go version
  printf 'Bind head %s\nMesh source %s (%s)\nMesh workers %s\n' "$(git -C "$repo" rev-parse HEAD)" "$pin" "$profile" "$workers"
  "$compiler" --version
  "${docker[@]}" version --format 'Docker Engine {{.Server.Version}} on {{.Server.Os}}/{{.Server.Arch}}'
  printf 'Envoy image %s\n' "$image"
  ulimit -n
} > "$work/environment.txt"
MESH_RT_LIB_PATH="$runtime" "$compiler" build "$gate" --opt-level 2 --output "$work/mesh-gateway"
GOMAXPROCS=2 go build -p 2 -o "$work/load" "$gate"/*.go

mesh_port=$(python3 - <<'PY'
import socket
with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    print(listener.getsockname()[1])
PY
)
GATE_MESH_PORT="$mesh_port" MESH_SCHEDULER_MIN_WORKERS="$workers" MESH_SCHEDULER_MAX_WORKERS="$workers" \
  "$work/mesh-gateway" > "$work/mesh.log" 2>&1 &
mesh_pid=$!
for ((attempt = 0; attempt < 100; attempt++)); do
  if grep -Fq "HTTP server listening on [::]:$mesh_port" "$work/mesh.log"; then
    break
  fi
  kill -0 "$mesh_pid" 2>/dev/null || break
  sleep 0.1
done
if ! grep -Fq "HTTP server listening on [::]:$mesh_port" "$work/mesh.log"; then
  cat "$work/mesh.log" >&2
  exit 1
fi

sed "s/MESH_PORT/$mesh_port/" "$gate/envoy.yaml" > "$work/envoy.yaml"
host_args=()
if [[ "$(uname -s)" == Linux ]]; then
  host_args=(--add-host host.docker.internal:host-gateway)
fi
container_started=true
"${docker[@]}" run --detach --pull=never --name "$container" "${host_args[@]}" \
  --cpus 2 --memory 256m --pids-limit 64 --ulimit nofile=4096:4096 \
  --publish 127.0.0.1::8080 --publish 127.0.0.1::9901 \
  --mount "type=bind,src=$work/envoy.yaml,dst=/etc/envoy/envoy.yaml,readonly" \
  "$image" --config-path /etc/envoy/envoy.yaml --log-level warning --concurrency 2 > "$work/container.id"
proxy=$("${docker[@]}" port "$container" 8080/tcp)
admin=$("${docker[@]}" port "$container" 9901/tcp)
"${docker[@]}" exec "$container" envoy --version >> "$work/environment.txt"

ready=false
for ((attempt = 0; attempt < 100; attempt++)); do
  if [[ "$(curl --noproxy '*' -fsS --max-time 1 "http://$proxy/healthz" 2>/dev/null)" == bind-gateway-gate ]]; then
    ready=true
    break
  fi
  sleep 0.1
done
if [[ "$ready" != true ]]; then
  echo "Mesh did not become ready through Envoy." >&2
  exit 1
fi

GOMAXPROCS=4 GOMEMLIMIT=256MiB "$work/load" "$@" -proxy "$proxy" -admin "$admin" -output "$work/result.json" &
load_pid=$!
if wait "$load_pid"; then
  load_status=0
else
  load_status=$?
fi
load_pid=
exit "$load_status"
