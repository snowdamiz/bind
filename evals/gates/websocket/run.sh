#!/usr/bin/env bash
set -euo pipefail

gate_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd "$gate_dir/../../.." && pwd)
mesh_source=$(cd "${MESH_SOURCE:-$repo_dir/vendor/mesh}" && pwd)
mesh_pin=61f423a8a32eff8ab929df84c10411b17e5ff088
mesh_head=$(git -C "$mesh_source" rev-parse HEAD)
if [[ "$mesh_head" != "$mesh_pin" || -n $(git -C "$mesh_source" status --porcelain) ]]; then
  echo "Expected a clean Mesh checkout at $mesh_pin. Found $mesh_head." >&2
  exit 1
fi

profile=${MESH_PROFILE:-release}
case "$profile" in
  release|debug) ;;
  *) echo "MESH_PROFILE must be release or debug" >&2; exit 1 ;;
esac
seconds=${GATE_SECONDS:-600}
connections=${GATE_CONNECTIONS:-1000}
if [[ ! "$seconds" =~ ^[1-9][0-9]*$ || ! "$connections" =~ ^[1-9][0-9]*$ ]]; then
  echo "GATE_SECONDS and GATE_CONNECTIONS must be positive integers" >&2
  exit 1
fi

mkdir -p "$repo_dir/.build"
run_dir=$(mktemp -d "$repo_dir/.build/websocket.XXXXXX")
project="bind-ws-$(basename "$run_dir" | cut -d. -f2 | tr '[:upper:]' '[:lower:]')"
export GATE_ENVOY_CONFIG="$run_dir/envoy.yaml"
compose=(docker compose --project-name "$project" --file "$gate_dir/compose.yml")
mesh_pid=
envoy_started=false

cleanup() {
  status=$?
  trap - EXIT
  if [[ "$envoy_started" == true ]]; then
    "${compose[@]}" logs --no-color >"$run_dir/envoy.log" 2>&1 || true
    if ! "${compose[@]}" down; then
      status=1
    fi
  fi
  if [[ -n "$mesh_pid" ]]; then
    kill "$mesh_pid" 2>/dev/null || true
    wait "$mesh_pid" 2>/dev/null || true
  fi
  echo "WebSocket gate output: $run_dir"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "WebSocket gate project: $project"
echo "WebSocket gate output: $run_dir"
echo "Mesh source: $mesh_head ($profile)"
target_dir=${CARGO_TARGET_DIR:-$mesh_source/target}
meshc="$target_dir/$profile/meshc"
runtime="$target_dir/$profile/libmesh_rt.a"
if [[ ! -x "$meshc" || ! -f "$runtime" ]]; then
  echo "Build meshc and mesh-rt from MESH_SOURCE before running this gate." >&2
  exit 1
fi
"$meshc" --version
MESH_RT_LIB_PATH="$runtime" \
  "$meshc" build "$gate_dir/server.mpl" --opt-level 2 --output "$run_dir/server"
"${GATE_PYTHON:-python3}" -m venv "$run_dir/venv"
"$run_dir/venv/bin/python" -m pip install -r "$gate_dir/requirements.txt"

GATE_SECONDS="$seconds" "$run_dir/server" >"$run_dir/mesh.log" 2>&1 &
mesh_pid=$!
mesh_port=
for ((attempt = 0; attempt < 100; attempt++)); do
  mesh_port=$(sed -n 's/.*WebSocket server listening on 0\.0\.0\.0:\([0-9][0-9]*\)$/\1/p' "$run_dir/mesh.log")
  if [[ -n "$mesh_port" ]]; then
    break
  fi
  kill -0 "$mesh_pid" 2>/dev/null || break
  sleep 0.1
done
if [[ -z "$mesh_port" ]]; then
  cat "$run_dir/mesh.log" >&2
  echo "Mesh did not start listening" >&2
  exit 1
fi
sed "s/MESH_PORT/$mesh_port/" "$gate_dir/envoy.yaml" >"$GATE_ENVOY_CONFIG"
envoy_started=true
"${compose[@]}" up --detach
proxy=$("${compose[@]}" port envoy 8080)
admin=$("${compose[@]}" port envoy 9901)
echo "Listeners: Mesh $mesh_port, Envoy $proxy, Envoy admin $admin"
ready=false
for ((attempt = 0; attempt < 100; attempt++)); do
  if curl --noproxy '*' -fsS --max-time 1 "http://$admin/ready" > /dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 0.1
done
if [[ "$ready" != true ]]; then
  echo "Envoy did not become ready" >&2
  exit 1
fi

"$run_dir/venv/bin/python" "$gate_dir/client.py" \
  --url "ws://$proxy/ws" --admin "http://$admin" --server-log "$run_dir/mesh.log" \
  --seconds "$seconds" --connections "$connections" --output "$run_dir/result.json"
