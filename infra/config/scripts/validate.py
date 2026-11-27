#!/usr/bin/env python3
"""Offline validation suite for Bind Ansible host configuration (T0.4.3).

Renders every Jinja2 template against the fixture staging inventory using
Ansible's own InventoryManager + VariableManager + Templar (no SSH, no real
hosts, no provisioning, no network calls) and verifies structural and security
invariants for Envoy, ClickHouse, PostgreSQL, WireGuard, nftables, LUKS/Tang,
and systemd units.
"""

from __future__ import annotations

import configparser
import ipaddress
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

import yaml
from ansible.inventory.manager import InventoryManager
from ansible.parsing.dataloader import DataLoader
from ansible.template import Templar
from ansible.vars.manager import VariableManager

try:
    from ansible.template import trust_as_template
except ImportError:  # pragma: no cover - ansible-core < 2.19 compatibility

    def trust_as_template(value):
        return value


CONFIG_ROOT = Path(__file__).resolve().parent.parent
REPO_ROOT = CONFIG_ROOT.parent.parent
INVENTORY_PATH = CONFIG_ROOT / "inventories" / "staging" / "hosts.yml"
ROLES_DIR = CONFIG_ROOT / "roles"
MONITORING_LOADER_RULES_PATH = REPO_ROOT / "monitoring" / "prometheus" / "rules" / "loader.yml"

# Allowed placeholder public IP ranges (RFC 5737 documentation blocks)
DOC_NETWORKS = [
    ipaddress.ip_network("192.0.2.0/24"),
    ipaddress.ip_network("198.51.100.0/24"),
    ipaddress.ip_network("203.0.113.0/24"),
]

# Simple secret/private-key detector for files committed in infra/config
SECRET_PATTERNS = [
    re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"),
    re.compile(r"(?i)^\s*PrivateKey\s*=\s*[A-Za-z0-9+/=]{40,}\s*$", re.MULTILINE),
]


def trust_recursive(obj):
    if isinstance(obj, str):
        return trust_as_template(obj)
    if isinstance(obj, list):
        return [trust_recursive(item) for item in obj]
    if isinstance(obj, dict):
        return {k: trust_recursive(v) for k, v in obj.items()}
    return obj


def load_role_defaults(role_name: str) -> dict:
    defaults_file = ROLES_DIR / role_name / "defaults" / "main.yml"
    if not defaults_file.exists():
        return {}
    return trust_recursive(yaml.safe_load(defaults_file.read_text()) or {})


def render_template(loader: DataLoader, host_vars: dict, role_name: str, template_path: Path) -> str:
    merged = {}
    merged.update(load_role_defaults(role_name))
    merged.update(host_vars)
    templar = Templar(loader=loader, variables=merged)
    return templar.template(trust_as_template(template_path.read_text()), preserve_trailing_newlines=True)


def check_placeholder_addresses(all_host_vars: dict[str, dict]) -> None:
    for host_name, hvars in all_host_vars.items():
        pub = ipaddress.ip_address(hvars["public_ip"])
        if not any(pub in net for net in DOC_NETWORKS):
            raise AssertionError(f"{host_name}: public_ip {pub} is not in RFC 5737 documentation space")

        for field in ("vrack_ip", "wireguard_ip"):
            addr = ipaddress.ip_address(hvars[field])
            if not addr.is_private:
                raise AssertionError(f"{host_name}: {field} {addr} is not RFC 1918 private")

        if hvars.get("ansible_host") != hvars["wireguard_ip"]:
            raise AssertionError(
                f"{host_name}: ansible_host ({hvars.get('ansible_host')}) must default to wireguard_ip ({hvars['wireguard_ip']})"
            )

        if hvars.get("tls_generate_staging_placeholders") is not False:
            raise AssertionError(
                f"{host_name}: tls_generate_staging_placeholders must be false in staging so shared signed CA/leaf certs are required"
            )


def check_no_committed_secrets() -> None:
    for path in CONFIG_ROOT.rglob("*"):
        if not path.is_file() or path.name == "validate.py":
            continue
        text = path.read_text(errors="ignore")
        for pat in SECRET_PATTERNS:
            if pat.search(text):
                raise AssertionError(f"Potential secret material matched in {path.relative_to(CONFIG_ROOT)}")


def validate_envoy(rendered: str) -> None:
    doc = yaml.safe_load(rendered)
    assert isinstance(doc, dict), "envoy.yaml did not parse as a YAML mapping"

    admin_addr = doc["admin"]["address"]["socket_address"]
    assert admin_addr["address"] == "127.0.0.1", "Envoy admin must bind strictly to 127.0.0.1"

    listeners = {lst["name"]: lst for lst in doc["static_resources"]["listeners"]}
    assert {
        "public_https",
        "vrack_prometheus",
        "postgres_leader_loopback",
        "clickhouse_logs_loopback",
    } <= set(listeners)

    # Check public HTTPS listener: TLS 1.2+, ALPN h2, Cloudflare AOP mTLS, buffer, gRPC reverse bridge
    pub_fc = listeners["public_https"]["filter_chains"][0]
    tls_cfg = pub_fc["transport_socket"]["typed_config"]
    assert tls_cfg["require_client_certificate"] is True, "Cloudflare AOP require_client_certificate must be enabled"
    alpn = tls_cfg["common_tls_context"]["alpn_protocols"]
    assert "h2" in alpn, "ALPN h2 is required for Cloudflare gRPC connections (section 15)"

    hcm = pub_fc["filters"][0]["typed_config"]
    http_filter_names = [f["name"] for f in hcm["http_filters"]]
    assert "envoy.filters.http.buffer" in http_filter_names
    assert "envoy.filters.http.grpc_http1_reverse_bridge" in http_filter_names
    assert http_filter_names[-1] == "envoy.filters.http.router"

    vhosts = {vh["name"]: vh for vh in hcm["route_config"]["virtual_hosts"]}
    assert {"bind_ingest", "bind_api", "bind_admin"} <= set(vhosts)

    # Verify public ingress NEVER routes to the ClickHouse logs upstream cluster
    for vh in hcm["route_config"]["virtual_hosts"]:
        for route in vh["routes"]:
            route_target = route.get("route", {}).get("cluster")
            assert route_target != "clickhouse_logs_upstream", (
                f"Public virtual host {vh['name']} must never route to clickhouse_logs_upstream"
            )

    # Verify vrack_prometheus never routes to ClickHouse
    prom_hcm = listeners["vrack_prometheus"]["filter_chains"][0]["filters"][0]["typed_config"]
    for vh in prom_hcm["route_config"]["virtual_hosts"]:
        for route in vh["routes"]:
            assert route.get("route", {}).get("cluster") != "clickhouse_logs_upstream"

    # Verify /v1/admin is blocked on api.<domain> and allowed on admin.<domain>
    api_admin_routes = [r for r in vhosts["bind_api"]["routes"] if r["match"].get("prefix") == "/v1/admin"]
    assert api_admin_routes and api_admin_routes[0]["direct_response"]["status"] == 404
    ws_routes = [r for r in vhosts["bind_api"]["routes"] if r["match"].get("prefix") == "/v1/ws"]
    assert len(ws_routes) == 2, "WebSocket route must allow exact app Origin and reject all others"
    assert ws_routes[1]["direct_response"]["status"] == 403

    # Verify dedicated loopback-only HTTP listener for Bind API ClickHouse logs reader
    ch_lst = listeners["clickhouse_logs_loopback"]
    ch_addr = ch_lst["address"]["socket_address"]
    assert ch_addr["address"] == "127.0.0.1", "clickhouse_logs_loopback must bind strictly to 127.0.0.1"
    assert ch_addr["port_value"] == 18123
    ch_fc = ch_lst["filter_chains"][0]
    assert "transport_socket" not in ch_fc, "clickhouse_logs_loopback must accept local HTTP from Mesh API"
    ch_hcm = ch_fc["filters"][0]["typed_config"]
    assert ch_hcm["@type"].endswith("HttpConnectionManager")
    assert ch_hcm.get("normalize_path", False) is False
    ch_vhosts = ch_hcm["route_config"]["virtual_hosts"]
    assert len(ch_vhosts) == 1
    ch_routes = ch_vhosts[0]["routes"]
    assert len(ch_routes) == 1
    assert ch_routes[0]["match"] == {"prefix": "/"}
    assert ch_routes[0]["route"]["cluster"] == "clickhouse_logs_upstream"
    assert "prefix_rewrite" not in ch_routes[0]["route"]
    assert "request_headers_to_add" not in ch_routes[0]
    assert "request_headers_to_remove" not in ch_routes[0]

    # Verify gateway cluster concurrency cap (400) and max_requests_per_connection=1
    clusters = {c["name"]: c for c in doc["static_resources"]["clusters"]}
    gw = clusters["bind_gateway"]
    assert gw["circuit_breakers"]["thresholds"][0]["max_requests"] == 400
    proto_opts = gw["typed_extension_protocol_options"]["envoy.extensions.upstreams.http.v3.HttpProtocolOptions"]
    assert proto_opts["common_http_protocol_options"]["max_requests_per_connection"] == 1
    assert gw["health_checks"][0]["http_health_check"]["path"] == "/readyz"

    # Verify loopback Postgres proxy points to staging-data-01 over vRack
    pg_ep = clusters["postgres_primary"]["load_assignment"]["endpoints"][0]["lb_endpoints"][0]
    assert pg_ep["endpoint"]["address"]["socket_address"]["address"] == "10.20.0.12"
    assert pg_ep["endpoint"]["address"]["socket_address"]["port_value"] == 5432

    # Verify ClickHouse logs upstream cluster uses configured vRack endpoint + internal CA + IP SAN verification
    ch_cluster = clusters["clickhouse_logs_upstream"]
    assert ch_cluster["type"] == "STATIC"
    ch_ep = ch_cluster["load_assignment"]["endpoints"][0]["lb_endpoints"][0]
    assert ch_ep["endpoint"]["address"]["socket_address"]["address"] == "10.20.0.12"
    assert ch_ep["endpoint"]["address"]["socket_address"]["port_value"] == 8443
    ch_tls = ch_cluster["transport_socket"]["typed_config"]
    assert ch_tls["@type"].endswith("UpstreamTlsContext")
    assert "sni" not in ch_tls, "RFC 6066 forbids IP literals in TLS SNI"
    ch_common_tls = ch_tls["common_tls_context"]
    assert ch_common_tls["tls_params"]["tls_minimum_protocol_version"] == "TLSv1_2"
    ch_val = ch_common_tls["validation_context"]
    assert ch_val["trusted_ca"]["filename"] == "/etc/bind/tls/internal-ca.crt"
    san_matchers = ch_val["match_typed_subject_alt_names"]
    assert san_matchers == [{"san_type": "IP_ADDRESS", "matcher": {"exact": "10.20.0.12"}}]


def validate_clickhouse_xml(name: str, rendered: str) -> None:
    root = ET.fromstring(rendered)
    assert root.tag == "clickhouse", f"{name}: root XML tag must be <clickhouse>"

    if name == "10-network-tls.xml.j2":
        assert root.find("https_port").text == "8443"
        assert root.find("tcp_port_secure").text == "9440"
        assert root.find("http_port").attrib.get("remove") == "1"
        assert root.find("tcp_port").attrib.get("remove") == "1"
    elif name == "20-storage-policy.xml.j2":
        data_path = root.find("path").text
        for disk in root.findall("./storage_configuration/disks/*"):
            disk_path = disk.find("path")
            if disk_path is not None:
                assert disk_path.text != data_path, (
                    f"ClickHouse rejects custom disk '{disk.tag}' whose path equals <path> ({data_path})"
                )
        policy = root.find("./storage_configuration/policies/hot_cold")
        assert policy is not None, "hot_cold storage policy is required for events DDL"
        assert policy.find("./volumes/hot/disk").text == "default"
        assert policy.find("./volumes/cold/disk") is not None
    elif name == "30-keeper.xml.j2":
        assert root.find("default_replica_path").text == "/clickhouse/tables/{shard}/{database}/{table}"
        assert root.find("default_replica_name").text == "{replica}"
    elif name == "40-metrics.xml.j2":
        assert root.find("custom_settings_prefixes").text == "SQL_"
        aci = root.find("access_control_improvements")
        assert aci is not None, "access_control_improvements block is required in 40-metrics.xml.j2"
        for flag in (
            "throw_on_unmatched_row_policies",
            "select_from_system_db_requires_grant",
            "select_from_information_schema_requires_grant",
            "readonly_restricts_set_role",
        ):
            assert aci.find(flag).text == "true", f"access_control_improvements.{flag} must be true"
        assert root.find("./prometheus/port").text == "9363"
    elif name == "50-access-profiles.xml.j2":
        # ClickHouse 26.3 rejects throw_on_unmatched_row_policies inside <profiles> (it belongs in config.d).
        assert root.find(".//throw_on_unmatched_row_policies") is None, (
            "throw_on_unmatched_row_policies must live in config.d <access_control_improvements>, not <profiles>"
        )
        expected_read_profiles = {
            "bind_chat": ("10", "1000000000", "5000"),
            "bind_chat_long": ("15", "1000000000", "5000"),
            "bind_dash": ("5", "500000000", "10000"),
            "bind_dash_long": ("15", "500000000", "10000"),
        }
        for prof_name, (max_time, max_rows, max_result) in expected_read_profiles.items():
            prof = root.find(f"./profiles/{prof_name}")
            assert prof is not None, f"Missing ClickHouse profile {prof_name}"
            assert prof.find("readonly").text == "0", f"{prof_name} must leave readonly=0 in profile (section 9)"
            assert prof.find("serialize_query_plan").text == "0"
            assert prof.find("max_execution_time").text == max_time
            assert prof.find("max_rows_to_read").text == max_rows
            assert prof.find("max_result_rows").text == max_result
            assert prof.find("timeout_overflow_mode").text == "throw"
            assert prof.find("./constraints/max_execution_time/const") is not None
            assert prof.find("./constraints/serialize_query_plan/const") is not None
        for sys_prof in ("bind_migrator", "bind_admin"):
            prof = root.find(f"./profiles/{sys_prof}")
            assert prof is not None and prof.find("readonly").text == "0"
        ops_prof = root.find("./profiles/ops_agent")
        assert ops_prof is not None and ops_prof.find("readonly").text == "1"


def validate_clickhouse_sql(name: str, rendered: str) -> None:
    if name == "init-roles.sql.j2":
        lines = [
            line.strip()
            for line in rendered.splitlines()
            if line.strip() and not line.lstrip().startswith("--")
        ]
        statements = "\n".join(lines)
        assert "CREATE DATABASE IF NOT EXISTS bind ENGINE = Atomic;" in statements
        assert "DROP QUOTA IF EXISTS bind_project_read_quota;" in statements
        assert "CREATE ROLE IF NOT EXISTS bind_migrator_role SETTINGS PROFILE 'bind_migrator';" in statements
        assert "GRANT ALL ON bind.* TO bind_migrator_role WITH GRANT OPTION;" in statements
        assert "GRANT SELECT ON system.databases TO bind_migrator_role;" in statements
        assert "GRANT CREATE ROLE, ALTER ROLE, SHOW ROLES ON *.* TO bind_migrator_role;" in statements
        assert (
            "GRANT CREATE SETTINGS PROFILE, ALTER SETTINGS PROFILE, SHOW SETTINGS PROFILES ON *.* TO bind_migrator_role;"
            in statements
        )
        assert "GRANT CREATE QUOTA, ALTER QUOTA, SHOW QUOTAS ON *.* TO bind_migrator_role;" in statements
        assert "GRANT ALL ON bind.* TO bind_admin_role;" in statements
        assert "TO bind_admin_role WITH GRANT OPTION" not in statements
        assert "CREATE ROLE IF NOT EXISTS ops_agent_role SETTINGS PROFILE 'ops_agent';" in statements
        for stmt in lines:
            for forbidden_prefix in (
                "CREATE USER",
                "CREATE QUOTA",
                "CREATE SETTINGS PROFILE",
                "CREATE ROW POLICY",
            ):
                assert not stmt.upper().startswith(forbidden_prefix), (
                    f"init-roles.sql.j2 must not run {forbidden_prefix!r}: {stmt}"
                )
        for forbidden in (
            "ACCESS MANAGEMENT",
            "ROLE ADMIN",
            "CREATE ROLE IF NOT EXISTS bind_chat_role",
            "CREATE ROLE IF NOT EXISTS bind_chat_long_range_role",
            "CREATE ROLE IF NOT EXISTS bind_dash_role",
            "CREATE ROLE IF NOT EXISTS bind_dash_long_range_role",
            "CREATE ROLE IF NOT EXISTS bind_backfill_role",
            "CREATE ROLE IF NOT EXISTS bind_load_role",
        ):
            assert forbidden not in statements, f"init-roles.sql.j2 must not contain {forbidden!r}"


def validate_postgres(name: str, rendered: str) -> None:
    if name == "99-bind.conf.j2":
        assert "ssl = on" in rendered
        assert "max_connections = 200" in rendered
        assert "idle_in_transaction_session_timeout = '10s'" in rendered
        assert "password_encryption = 'scram-sha-256'" in rendered
    elif name == "pg_hba.conf.j2":
        for line in rendered.splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            assert not stripped.startswith("host "), f"Plaintext TCP rule forbidden in pg_hba.conf: {stripped}"
    elif name == "pgbackrest.conf.j2":
        parser = configparser.ConfigParser()
        parser.read_string(rendered)
        assert parser["global"]["repo1-cipher-type"] == "aes-256-cbc"
        assert parser["global"]["repo1-type"] == "s3"
    elif name == "patroni.yml.j2":
        doc = yaml.safe_load(rendered)
        assert doc["bootstrap"]["dcs"]["synchronous_mode"] is True
        assert doc["restapi"]["listen"].endswith(":8008")
    elif name == "init-roles.sql.j2":
        assert "NOBYPASSRLS" in rendered
        assert "ALTER ROLE bind_api SET statement_timeout = '5s';" in rendered
        assert "ALTER ROLE bind_worker SET statement_timeout = '30s';" in rendered


def validate_systemd_unit(name: str, rendered: str) -> None:
    parser = configparser.ConfigParser(strict=False, interpolation=None)
    parser.read_string(rendered)
    assert "Unit" in parser
    if name.endswith(".mount.j2"):
        assert "Mount" in parser
        assert parser["Mount"].get("What") == "/dev/mapper/bind-data"
        assert parser["Mount"].get("Where") == "/srv/bind"
        assert "_netdev" in parser["Mount"].get("Options", "")
        return
    if name.endswith(".timer.j2"):
        assert "Timer" in parser
        return
    if name == "bind-worker-tarball.socket.j2":
        sock = parser["Socket"]
        assert sock.get("ListenStream") == "/run/bind-worker-tarball.sock"
        assert sock.get("Accept") == "yes"
        assert sock.get("SocketUser") == "bind-worker"
        assert sock.get("SocketMode") == "0600"
        return

    assert "Service" in parser
    svc = parser["Service"]
    env_vars: dict[str, str] = {}
    for line in rendered.splitlines():
        if line.startswith("Environment="):
            key, _, val = line[len("Environment=") :].partition("=")
            env_vars[key] = val

    if name == "bind-worker-tarball@.service.j2":
        assert svc.get("User") == "bind-worker-sandbox"
        assert svc.get("StandardInput") == "socket"
        assert svc.get("StandardError") == "null"
        assert svc.get("Restart") == "no"
        assert svc.get("KillMode") == "control-group"
        assert svc.get("NoNewPrivileges") == "yes"
        assert svc.get("RuntimeMaxSec") == "145s"
        assert svc.get("ExecStart", "").startswith("/usr/bin/env -i ")
        assert svc.get("ExecStart", "").endswith(" /opt/bind/slots/worker-sandbox/github-tarball-extractor")
        assert svc.get("ExecStopPost", "").startswith("/usr/bin/env -i ")
        assert {"/proc", "-/run/credentials"} <= set(svc.get("InaccessiblePaths", "").split())
        assert "LoadCredential" not in rendered
        assert "Environment" not in rendered
    elif name.startswith("bind-") and name.endswith(".service.j2") and "coredump" not in name:
        assert svc.get("Restart") == "always", f"{name}: Restart must be always"
        assert "MemoryMax" in svc, f"{name}: MemoryMax must be set (section 15)"
        assert svc.get("NoNewPrivileges") == "yes"
        for line in rendered.splitlines():
            if line.startswith("Environment="):
                upper = line.upper()
                for forbidden in ("PASSWORD", "SECRET", "API_KEY", "TOKEN", "PRIVATE_KEY"):
                    assert forbidden not in upper, f"{name}: secret-like env var forbidden: {line}"
    if name == "bind-worker-sandbox.service.j2":
        assert svc.get("ExecStart") == "/opt/bind/slots/worker-sandbox/worker"
    if name == "bind-api@.service.j2":
        assert env_vars.get("BIND_CLICKHOUSE_URL") == "https://10.20.0.12:8443"
        assert env_vars.get("BIND_LOGS_CLICKHOUSE_URL") == "http://127.0.0.1:18123"
        assert env_vars.get("BIND_CLICKHOUSE_CA") == "/etc/bind/tls/internal-ca.crt"
    if name == "bind-loader@.service.j2":
        assert svc.get("WatchdogSec") == "60s", "bind-loader must set WatchdogSec=60s (sections 6 & 15)"
        assert env_vars.get("BIND_CLICKHOUSE_URL") == "https://10.20.0.12:8443"
        assert "BIND_LOGS_CLICKHOUSE_URL" not in env_vars
    if name == "bind-worker.service.j2":
        assert env_vars.get("BIND_CLICKHOUSE_URL") == "https://10.20.0.12:8443"
        assert "BIND_LOGS_CLICKHOUSE_URL" not in env_vars
    if name == "bind-gateway@.service.j2":
        assert "BIND_CLICKHOUSE_URL" not in env_vars
        assert "BIND_LOGS_CLICKHOUSE_URL" not in env_vars
    if name == "bind-worker-sandbox.service.j2":
        assert svc.get("User") == "bind-worker-sandbox"
        assert "BIND_CLICKHOUSE_URL" not in rendered
        assert "BIND_LOGS_CLICKHOUSE_URL" not in rendered
        assert "BIND_R2_ENDPOINT" not in rendered


def validate_firewall(host_name: str, rendered: str) -> None:
    assert rendered.count("{") == rendered.count("}"), f"{host_name}: unbalanced braces in nftables.conf"
    assert "policy drop;" in rendered
    assert 'iifname "wg0" ip saddr @wg_admin_v4 tcp dport 22 accept' in rendered
    assert 'iifname "eno1" tcp dport 22 accept' not in rendered, "Public SSH must be closed by default"
    if host_name == "staging-app-01":
        assert "ip saddr @cloudflare_v4 tcp dport 443 accept" in rendered
        assert "ip6 saddr @cloudflare_v6 tcp dport 443 accept" in rendered
    else:
        assert "tcp dport 443 accept" not in rendered, "Data host must not expose port 443"


def validate_wireguard(rendered: str) -> None:
    assert "PostUp = /usr/bin/wg set %i private-key /etc/wireguard/wg0.key" in rendered
    assert "PrivateKey =" not in rendered, "WireGuard config must not embed raw private keys"
    assert "[Interface]" in rendered and "[Peer]" in rendered


def validate_monitoring_rules() -> None:
    monitoring_defaults = load_role_defaults("monitoring")
    assert monitoring_defaults.get("monitoring_prometheus_rules_enabled") is False, (
        "monitoring_prometheus_rules_enabled must default to false until an operations host exists"
    )

    staged_rules = ROLES_DIR / "monitoring" / "files" / "bind-loader-alerts.yml"
    assert staged_rules.is_file(), f"Missing staged monitoring rules file: {staged_rules}"
    assert MONITORING_LOADER_RULES_PATH.is_file(), (
        f"Missing canonical monitoring rules file: {MONITORING_LOADER_RULES_PATH}"
    )
    assert staged_rules.read_text() == MONITORING_LOADER_RULES_PATH.read_text(), (
        "Staged Ansible monitoring rules must match monitoring/prometheus/rules/loader.yml verbatim"
    )

    doc = yaml.safe_load(staged_rules.read_text())
    assert isinstance(doc, dict) and "groups" in doc
    groups = doc["groups"]
    assert len(groups) == 1
    group = groups[0]
    assert group["name"] == "bind_loader_unclaimed_segments"
    assert group["interval"] == "15s"

    rules = {r["alert"]: r for r in group["rules"]}
    assert set(rules) == {
        "BindLoaderOldestUnclaimedSegmentAgeWarning",
        "BindLoaderOldestUnclaimedSegmentAgePage",
    }

    expected = {
        "BindLoaderOldestUnclaimedSegmentAgeWarning": (">= 600", "warning", "false"),
        "BindLoaderOldestUnclaimedSegmentAgePage": (">= 3600", "critical", "true"),
    }
    for alert_name, (threshold, severity, paging) in expected.items():
        rule = rules[alert_name]
        expr = " ".join(rule["expr"].split())
        assert "bind_loader_oldest_unclaimed_segment_age_seconds" in expr
        assert "max by (shard)" in expr
        assert expr.endswith(threshold), f"{alert_name}: expected expr ending with {threshold!r}, got {expr!r}"
        assert rule.get("for") == "0s", f"{alert_name}: must not add extra hold duration"
        labels = rule["labels"]
        assert labels["severity"] == severity
        assert labels["paging"] == paging
        assert labels["service"] == "loader"
        assert labels["alert_group"] == "loader_unclaimed_segments"
        assert labels["runbook"] == "loader-oldest-unclaimed-segment"
        runbook_rel = rule["annotations"]["runbook_path"]
        assert (REPO_ROOT / runbook_rel).is_file(), f"{alert_name}: missing runbook {runbook_rel}"


def main() -> int:
    loader = DataLoader()
    inventory = InventoryManager(loader=loader, sources=[str(INVENTORY_PATH)])
    variable_manager = VariableManager(loader=loader, inventory=inventory)

    hosts = inventory.get_hosts()
    assert {h.name for h in hosts} == {"staging-app-01", "staging-data-01"}

    # Build resolved hostvars map (including cross-host hostvars and groups)
    raw_host_vars: dict[str, dict] = {}
    groups_map = {g: [h.name for h in inventory.groups[g].get_hosts()] for g in inventory.groups}
    for host in hosts:
        hv = variable_manager.get_vars(host=host, include_hostvars=False)
        hv["inventory_hostname"] = host.name
        hv["group_names"] = [g.name for g in host.get_groups() if g.name != "all"]
        hv["groups"] = groups_map
        raw_host_vars[host.name] = hv

    # Resolve top-level scalar expressions (e.g. ansible_host)
    resolved_host_vars: dict[str, dict] = {}
    for host_name, hv in raw_host_vars.items():
        hv_with_cross = dict(hv)
        hv_with_cross["hostvars"] = raw_host_vars
        templar = Templar(loader=loader, variables=hv_with_cross)
        resolved = {}
        for k, v in hv.items():
            if k in ("groups", "hostvars"):
                resolved[k] = v
            else:
                resolved[k] = templar.template(v)
        resolved["groups"] = groups_map
        resolved_host_vars[host_name] = resolved

    for host_name in resolved_host_vars:
        resolved_host_vars[host_name]["hostvars"] = resolved_host_vars

    check_placeholder_addresses(resolved_host_vars)
    check_no_committed_secrets()
    validate_monitoring_rules()

    role_targets = {
        "base": ["staging-app-01", "staging-data-01"],
        "wireguard": ["staging-app-01", "staging-data-01"],
        "firewall": ["staging-app-01", "staging-data-01"],
        "disk_encryption": ["staging-app-01", "staging-data-01"],
        "monitoring": ["staging-app-01", "staging-data-01"],
        "clickhouse": ["staging-data-01"],
        "postgres": ["staging-data-01"],
        "envoy": ["staging-app-01"],
        "bind_services": ["staging-app-01"],
    }

    rendered_count = 0
    for role_name, target_hosts in role_targets.items():
        templates_dir = ROLES_DIR / role_name / "templates"
        if not templates_dir.exists():
            continue
        for tpl in sorted(templates_dir.glob("*.j2")):
            for host_name in target_hosts:
                rendered = render_template(loader, resolved_host_vars[host_name], role_name, tpl)
                rendered_count += 1
                assert "{{" not in rendered and "{%" not in rendered, (
                    f"Unrendered Jinja expression in {role_name}/{tpl.name} for {host_name}"
                )

                if role_name == "envoy" and tpl.name == "envoy.yaml.j2":
                    validate_envoy(rendered)
                elif role_name == "clickhouse" and tpl.name.endswith(".xml.j2"):
                    validate_clickhouse_xml(tpl.name, rendered)
                elif role_name == "clickhouse" and tpl.name.endswith(".sql.j2"):
                    validate_clickhouse_sql(tpl.name, rendered)
                elif role_name == "postgres":
                    validate_postgres(tpl.name, rendered)
                elif role_name == "firewall" and tpl.name == "nftables.conf.j2":
                    validate_firewall(host_name, rendered)
                elif role_name == "wireguard" and tpl.name == "wg0.conf.j2":
                    validate_wireguard(rendered)
                elif role_name == "base" and tpl.name == "overrides.json.j2":
                    parsed = json.loads(rendered)
                    assert parsed["ingest_pause"] is False
                elif tpl.name.endswith((".service.j2", ".socket.j2", ".timer.j2", ".mount.j2")):
                    validate_systemd_unit(tpl.name, rendered)

    print(
        f"OK: validated staging fixture inventory (2 hosts), secret hygiene, and {rendered_count} rendered templates."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
