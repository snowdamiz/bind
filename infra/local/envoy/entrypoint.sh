#!/usr/bin/env bash
set -euo pipefail

BASE_CONFIG="/etc/envoy/envoy.yaml"
RENDERED_CONFIG="/tmp/envoy.rendered.yaml"

validate_port() {
  local name="$1"
  local value="$2"
  if [[ ! "$value" =~ ^[1-9][0-9]{0,4}$ ]] || (( value > 65535 )); then
    printf 'bind-local-envoy: %s must be an integer from 1 to 65535 (got %q)\n' "$name" "$value" >&2
    exit 2
  fi
}

validate_origin() {
  local origin="$1"
  if [[ ! "$origin" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[1-9][0-9]{0,4})?$ ]]; then
    printf 'bind-local-envoy: BIND_APP_ORIGIN must be a bare HTTP(S) origin with no path, query, or trailing slash (got %q)\n' "$origin" >&2
    exit 2
  fi
  if [[ "$origin" =~ :([0-9]+)$ ]]; then
    local port="${BASH_REMATCH[1]}"
    if (( port < 1 || port > 65535 )); then
      printf 'bind-local-envoy: BIND_APP_ORIGIN port must be from 1 to 65535 (got %q)\n' "$origin" >&2
      exit 2
    fi
  fi
}

GATEWAY_PORT="${GATEWAY_PORT:-8081}"
API_PORT="${API_PORT:-8082}"
WS_PORT="${BIND_INSTALL_WS_PORT:-}"
APP_ORIGIN="${BIND_APP_ORIGIN:-}"

validate_port "GATEWAY_PORT" "$GATEWAY_PORT"
validate_port "API_PORT" "$API_PORT"

WS_PORT_EFFECTIVE="8182"
ENABLE_INSTALL_WS="0"

if [[ -n "$WS_PORT" ]]; then
  validate_port "BIND_INSTALL_WS_PORT" "$WS_PORT"
  if [[ "$WS_PORT" == "$API_PORT" || "$WS_PORT" == "$GATEWAY_PORT" ]]; then
    printf 'bind-local-envoy: BIND_INSTALL_WS_PORT (%s) must be distinct from API_PORT (%s) and GATEWAY_PORT (%s)\n' \
      "$WS_PORT" "$API_PORT" "$GATEWAY_PORT" >&2
    exit 2
  fi
  if [[ -z "$APP_ORIGIN" ]]; then
    printf 'bind-local-envoy: BIND_APP_ORIGIN is required when BIND_INSTALL_WS_PORT is set\n' >&2
    exit 2
  fi
  validate_origin "$APP_ORIGIN"
  WS_PORT_EFFECTIVE="$WS_PORT"
  ENABLE_INSTALL_WS="1"
fi

awk \
  -v gw_port="$GATEWAY_PORT" \
  -v api_port="$API_PORT" \
  -v ws_port="$WS_PORT_EFFECTIVE" \
  -v app_origin="$APP_ORIGIN" \
  -v enable_ws="$ENABLE_INSTALL_WS" \
'
BEGIN {
  marker = "safe_regex: { regex: \"a^\" } # BIND_APP_ORIGIN_MATCHER"
  origin_replacements = 0
  gw_replaced = 0
  api_replaced = 0
  ws_replaced = 0
  cluster = ""
}
{
  line = $0
  if (line ~ /^    - name: bind_gateway$/) {
    cluster = "bind_gateway"
  } else if (line ~ /^    - name: bind_api$/) {
    cluster = "bind_api"
  } else if (line ~ /^    - name: bind_api_ws$/) {
    cluster = "bind_api_ws"
  } else if (line ~ /^    - name: /) {
    cluster = ""
  }

  idx = index(line, marker)
  if (idx > 0) {
    if (enable_ws == "1") {
      line = substr(line, 1, idx - 1) "exact: \"" app_origin "\""
    }
    origin_replacements++
  } else if (cluster == "bind_gateway" && index(line, "port_value: 8081") > 0) {
    p = index(line, "port_value: 8081")
    line = substr(line, 1, p - 1) "port_value: " gw_port
    gw_replaced++
  } else if (cluster == "bind_api" && index(line, "port_value: 8082") > 0) {
    p = index(line, "port_value: 8082")
    line = substr(line, 1, p - 1) "port_value: " api_port
    api_replaced++
  } else if (cluster == "bind_api_ws" && index(line, "port_value: 8182") > 0) {
    p = index(line, "port_value: 8182")
    line = substr(line, 1, p - 1) "port_value: " ws_port
    ws_replaced++
  }
  print line
}
END {
  if (origin_replacements != 2 || gw_replaced != 1 || api_replaced != 1 || ws_replaced != 1) {
    printf("bind-local-envoy: unexpected template substitution counts (origin=%d gw=%d api=%d ws=%d)\n",
      origin_replacements, gw_replaced, api_replaced, ws_replaced) > "/dev/stderr"
    exit 3
  }
}
' "$BASE_CONFIG" > "$RENDERED_CONFIG"

exec /usr/local/bin/envoy -c "$RENDERED_CONFIG" "$@"
