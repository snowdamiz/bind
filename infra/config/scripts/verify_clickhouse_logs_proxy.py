#!/usr/bin/env python3
"""End-to-end verification of the Envoy loopback -> ClickHouse TLS proxy.

Renders infra/config/roles/envoy/templates/envoy.yaml.j2 using Ansible's own
InventoryManager + VariableManager + Templar and exercises real Envoy 1.39.6
against disposable local TLS services and a disposable ClickHouse 26.3.72.6
HTTPS server:

1. `envoy --mode validate` on the unmodified staging fixture render.
2. Live TLS acceptance with a shared internal CA + matching IP SAN, verifying
   exact preservation of HTTP method, path, query string, body, and
   ClickHouse credential headers (`X-ClickHouse-User`, `X-ClickHouse-Key`),
   plus Envoy SSL handshake stats.
3. Loopback-only binding proof (connections to Envoy's non-loopback IP on
   18123 are refused) and public ingress isolation (port 443 never routes to
   `clickhouse_logs_upstream`).
4. Live TLS rejection for wrong issuer (rogue CA and self-signed placeholder
   cert, even with matching IP SAN) verified via HTTP 503, Envoy
   `ssl.fail_verify_error >= 1`, `ssl.handshake == 0`, and zero upstream
   requests.
5. Live TLS rejection for wrong SAN (wrong IP SAN and DNS-only SAN signed by
   the trusted internal CA) verified via HTTP 503, Envoy
   `ssl.fail_verify_san >= 1`, `ssl.handshake == 0`, and zero upstream
   requests.
6. Live ClickHouse 26.3.72.6 HTTPS end-to-end read-role enforcement
   (`bind_dash` / `bind_dash_role`, `readonly=1`, `SQL_bind_project` row
   policy, write rejection, readonly setting-override rejection, and
   unauthenticated rejection).
"""

from __future__ import annotations

import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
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
INVENTORY_PATH = CONFIG_ROOT / "inventories" / "staging" / "hosts.yml"
ROLES_DIR = CONFIG_ROOT / "roles"
ENVOY_TEMPLATE = ROLES_DIR / "envoy" / "templates" / "envoy.yaml.j2"

DEFAULT_ENVOY_IMAGE = (
    "envoyproxy/envoy@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed"
)
DEFAULT_NODE_IMAGE = "node:26.13.1-bookworm-slim"
DEFAULT_CLICKHOUSE_IMAGE = "clickhouse/clickhouse-server:26.3.72.6"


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


def resolve_staging_vars(
    app_vrack_ip: str | None = None,
    data_vrack_ip: str | None = None,
) -> tuple[DataLoader, dict[str, dict]]:
    loader = DataLoader()
    inventory = InventoryManager(loader=loader, sources=[str(INVENTORY_PATH)])
    variable_manager = VariableManager(loader=loader, inventory=inventory)

    hosts = inventory.get_hosts()
    groups_map = {g: [h.name for h in inventory.groups[g].get_hosts()] for g in inventory.groups}
    raw_host_vars: dict[str, dict] = {}
    for host in hosts:
        hv = variable_manager.get_vars(host=host, include_hostvars=False)
        hv["inventory_hostname"] = host.name
        hv["group_names"] = [g.name for g in host.get_groups() if g.name != "all"]
        hv["groups"] = groups_map
        if host.name == "staging-app-01" and app_vrack_ip is not None:
            hv["vrack_ip"] = app_vrack_ip
        if host.name == "staging-data-01" and data_vrack_ip is not None:
            hv["vrack_ip"] = data_vrack_ip
        raw_host_vars[host.name] = hv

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

    return loader, resolved_host_vars


def render_role_template(
    loader: DataLoader,
    host_vars: dict,
    role_name: str,
    template_path: Path,
    extra_vars: dict | None = None,
) -> str:
    merged = {}
    merged.update(load_role_defaults(role_name))
    merged.update(host_vars)
    if extra_vars:
        merged.update(trust_recursive(extra_vars))
    templar = Templar(loader=loader, variables=merged)
    rendered = templar.template(
        trust_as_template(template_path.read_text()),
        preserve_trailing_newlines=True,
    )
    assert "{{" not in rendered and "{%" not in rendered, f"Unrendered Jinja in {template_path.name}"
    return rendered


def run_cmd(cmd: list[str], *, check: bool = True, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        check=check,
        text=True,
        input=input_text,
        capture_output=True,
    )


def gen_ca(out_dir: Path, name: str, cn: str) -> tuple[Path, Path]:
    key = out_dir / f"{name}.key"
    crt = out_dir / f"{name}.crt"
    run_cmd(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "ec",
            "-pkeyopt",
            "ec_paramgen_curve:prime256v1",
            "-nodes",
            "-days",
            "2",
            "-keyout",
            str(key),
            "-out",
            str(crt),
            "-subj",
            f"/CN={cn}",
            "-addext",
            "basicConstraints=critical,CA:TRUE",
            "-addext",
            "keyUsage=critical,keyCertSign,cRLSign",
            "-addext",
            "subjectKeyIdentifier=hash",
        ]
    )
    os.chmod(crt, 0o644)
    os.chmod(key, 0o644)
    return crt, key


def gen_leaf(
    out_dir: Path,
    name: str,
    cn: str,
    san_ext: str,
    ca_crt: Path,
    ca_key: Path,
    eku: str = "serverAuth",
) -> tuple[Path, Path]:
    key = out_dir / f"{name}.key"
    csr = out_dir / f"{name}.csr"
    ext = out_dir / f"{name}.ext"
    crt = out_dir / f"{name}.crt"
    run_cmd(
        [
            "openssl",
            "req",
            "-new",
            "-newkey",
            "ec",
            "-pkeyopt",
            "ec_paramgen_curve:prime256v1",
            "-nodes",
            "-keyout",
            str(key),
            "-out",
            str(csr),
            "-subj",
            f"/CN={cn}",
        ]
    )
    ext.write_text(
        f"basicConstraints=critical,CA:FALSE\n"
        f"keyUsage=critical,digitalSignature\n"
        f"subjectKeyIdentifier=hash\n"
        f"authorityKeyIdentifier=keyid:always,issuer\n"
        f"extendedKeyUsage={eku}\n"
        f"subjectAltName={san_ext}\n"
    )
    run_cmd(
        [
            "openssl",
            "x509",
            "-req",
            "-in",
            str(csr),
            "-CA",
            str(ca_crt),
            "-CAkey",
            str(ca_key),
            "-CAcreateserial",
            "-out",
            str(crt),
            "-days",
            "2",
            "-extfile",
            str(ext),
        ]
    )
    os.chmod(crt, 0o644)
    os.chmod(key, 0o644)
    return crt, key


def gen_self_signed(out_dir: Path, name: str, cn: str, san_ext: str) -> tuple[Path, Path]:
    key = out_dir / f"{name}.key"
    crt = out_dir / f"{name}.crt"
    run_cmd(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "ec",
            "-pkeyopt",
            "ec_paramgen_curve:prime256v1",
            "-nodes",
            "-days",
            "2",
            "-keyout",
            str(key),
            "-out",
            str(crt),
            "-subj",
            f"/CN={cn}",
            "-addext",
            f"subjectAltName={san_ext}",
        ]
    )
    os.chmod(crt, 0o644)
    os.chmod(key, 0o644)
    return crt, key


MOCK_TLS_SERVER_JS = textwrap.dedent(
    """\
    const fs = require('fs');
    const https = require('https');

    const certPath = process.env.CERT_PATH;
    const keyPath = process.env.KEY_PATH;
    const logPath = process.env.LOG_PATH;
    const port = Number(process.env.PORT || '8443');

    const server = https.createServer(
      {
        cert: fs.readFileSync(certPath),
        key: fs.readFileSync(keyPath),
        minVersion: 'TLSv1.2',
      },
      (req, res) => {
        const chunks = [];
        req.on('data', (c) => chunks.push(c));
        req.on('end', () => {
          const record = {
            method: req.method,
            url: req.url,
            headers: req.headers,
            body: Buffer.concat(chunks).toString('utf8'),
          };
          fs.appendFileSync(logPath, JSON.stringify(record) + '\\n');
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify(record));
        });
      }
    );

    server.listen(port, '0.0.0.0', () => {
      console.log('MOCK_READY ' + port);
    });
    """
)

HTTP_PROBE_JS = textwrap.dedent(
    """\
    const fs = require('fs');
    const http = require('http');
    const https = require('https');
    const net = require('net');

    const spec = JSON.parse(process.argv[2]);

    if (spec.mode === 'tcp_probe') {
      const sock = net.createConnection({ host: spec.host, port: spec.port, timeout: 3000 });
      sock.on('connect', () => {
        console.log(JSON.stringify({ connected: true }));
        sock.destroy();
      });
      sock.on('error', (err) => {
        console.log(JSON.stringify({ connected: false, code: err.code || err.message }));
      });
      sock.on('timeout', () => {
        console.log(JSON.stringify({ connected: false, code: 'TIMEOUT' }));
        sock.destroy();
      });
    } else {
      const isHttps = spec.protocol === 'https';
      const mod = isHttps ? https : http;
      const opts = {
        hostname: spec.host,
        port: spec.port,
        path: spec.path,
        method: spec.method || 'GET',
        headers: spec.headers || {},
        timeout: 10000,
      };
      if (isHttps) {
        opts.ca = fs.readFileSync(spec.ca);
        if (spec.cert) opts.cert = fs.readFileSync(spec.cert);
        if (spec.key) opts.key = fs.readFileSync(spec.key);
        if (spec.servername) opts.servername = spec.servername;
        opts.rejectUnauthorized = true;
      }
      const req = mod.request(opts, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          console.log(
            JSON.stringify({
              status: res.statusCode,
              headers: res.headers,
              body: Buffer.concat(chunks).toString('utf8'),
            })
          );
        });
      });
      req.on('error', (err) => {
        console.log(JSON.stringify({ error: err.code || err.message, message: err.message }));
      });
      if (spec.body) req.write(spec.body);
      req.end();
    }
    """
)


def parse_envoy_stats(body: str) -> dict[str, int]:
    stats: dict[str, int] = {}
    for line in body.splitlines():
        if ":" not in line:
            continue
        key, _, val = line.partition(":")
        val = val.strip()
        if val.isdigit():
            stats[key.strip()] = int(val)
    return stats


class DockerHarness:
    def __init__(self, tmp_dir: Path, envoy_image: str, node_image: str, ch_image: str) -> None:
        self.tmp_dir = tmp_dir
        self.envoy_image = envoy_image
        self.node_image = node_image
        self.ch_image = ch_image
        self.run_id = secrets.token_hex(4)
        self.network = f"bind-ch-proxy-{self.run_id}"
        self.containers: list[str] = []
        self.probe_script = tmp_dir / "probe.js"
        self.probe_script.write_text(HTTP_PROBE_JS)
        self.mock_script = tmp_dir / "mock_tls_server.js"
        self.mock_script.write_text(MOCK_TLS_SERVER_JS)

    def create_network(self) -> None:
        run_cmd(["docker", "network", "create", "--driver", "bridge", self.network])

    def cleanup(self) -> None:
        for name in reversed(self.containers):
            subprocess.run(["docker", "rm", "-f", name], capture_output=True, check=False)
        subprocess.run(["docker", "network", "rm", self.network], capture_output=True, check=False)

    def container_ip(self, name: str) -> str:
        res = run_cmd(
            [
                "docker",
                "inspect",
                "-f",
                f"{{{{(index .NetworkSettings.Networks \"{self.network}\").IPAddress}}}}",
                name,
            ]
        )
        ip = res.stdout.strip()
        assert ip, f"Could not determine IP for container {name}"
        return ip

    def start_envoy(
        self,
        label: str,
        envoy_cfg_path: Path,
        tls_dir: Path,
        *,
        prealloc_ip: str | None = None,
    ) -> tuple[str, str]:
        name = f"bind-envoy-{label}-{self.run_id}"
        cmd = [
            "docker",
            "run",
            "-d",
            "--name",
            name,
            "--network",
            self.network,
            "-v",
            f"{envoy_cfg_path}:/etc/envoy/envoy.yaml:ro",
            "-v",
            f"{tls_dir}:/etc/bind/tls:ro",
        ]
        if prealloc_ip:
            cmd.extend(["--ip", prealloc_ip])
        cmd.extend(
            [
                self.envoy_image,
                "-c",
                "/etc/envoy/envoy.yaml",
                "--concurrency",
                "1",
                "--log-level",
                "warning",
            ]
        )
        run_cmd(cmd)
        self.containers.append(name)
        ip = self.container_ip(name)
        for _ in range(60):
            res = self.probe_from_container_net(
                name,
                {"protocol": "http", "host": "127.0.0.1", "port": 9901, "path": "/ready", "method": "GET"},
            )
            if res.get("status") == 200 and "LIVE" in res.get("body", ""):
                return name, ip
            time.sleep(0.15)
        logs = run_cmd(["docker", "logs", name], check=False)
        raise RuntimeError(f"Envoy {name} failed to become ready:\n{logs.stdout}\n{logs.stderr}")

    def envoy_ssl_stats(self, envoy_container: str) -> dict[str, int]:
        res = self.probe_from_container_net(
            envoy_container,
            {
                "protocol": "http",
                "host": "127.0.0.1",
                "port": 9901,
                "path": "/stats?filter=cluster.clickhouse_logs_upstream.ssl",
                "method": "GET",
            },
        )
        assert res.get("status") == 200, f"Failed to read Envoy stats: {res}"
        return parse_envoy_stats(res.get("body", ""))

    def probe_from_container_net(self, target_container: str, spec: dict, extra_mounts: list[str] | None = None) -> dict:
        cmd = [
            "docker",
            "run",
            "--rm",
            "--network",
            f"container:{target_container}",
            "-v",
            f"{self.probe_script}:/app/probe.js:ro",
        ]
        for mount in extra_mounts or []:
            cmd.extend(["-v", mount])
        cmd.extend([self.node_image, "node", "/app/probe.js", json.dumps(spec)])
        res = run_cmd(cmd)
        return json.loads(res.stdout.strip())

    def probe_from_bridge(self, spec: dict) -> dict:
        res = run_cmd(
            [
                "docker",
                "run",
                "--rm",
                "--network",
                self.network,
                "-v",
                f"{self.probe_script}:/app/probe.js:ro",
                self.node_image,
                "node",
                "/app/probe.js",
                json.dumps(spec),
            ]
        )
        return json.loads(res.stdout.strip())


def prepare_envoy_tls_dir(
    base_dir: Path,
    internal_ca_crt: Path,
    origin_crt: Path,
    origin_key: Path,
    aop_ca_crt: Path,
) -> Path:
    tls_dir = base_dir / "envoy_tls"
    tls_dir.mkdir(exist_ok=True)
    shutil.copy(internal_ca_crt, tls_dir / "internal-ca.crt")
    shutil.copy(origin_crt, tls_dir / "origin.crt")
    shutil.copy(origin_key, tls_dir / "origin.key")
    shutil.copy(aop_ca_crt, tls_dir / "cloudflare-origin-pull-ca.pem")
    for p in tls_dir.iterdir():
        os.chmod(p, 0o644)
    return tls_dir


def run_envoy_validate(envoy_image: str, envoy_cfg_path: Path, tls_dir: Path) -> None:
    res = run_cmd(
        [
            "docker",
            "run",
            "--rm",
            "-v",
            f"{envoy_cfg_path}:/etc/envoy/envoy.yaml:ro",
            "-v",
            f"{tls_dir}:/etc/bind/tls:ro",
            envoy_image,
            "--mode",
            "validate",
            "-c",
            "/etc/envoy/envoy.yaml",
        ]
    )
    combined = res.stdout + res.stderr
    assert "configuration '/etc/envoy/envoy.yaml' OK" in combined, combined


def main() -> int:
    envoy_image = os.environ.get("BIND_ENVOY_IMAGE", DEFAULT_ENVOY_IMAGE)
    node_image = os.environ.get("BIND_NODE_IMAGE", DEFAULT_NODE_IMAGE)
    ch_image = os.environ.get("BIND_CLICKHOUSE_IMAGE", DEFAULT_CLICKHOUSE_IMAGE)

    with tempfile.TemporaryDirectory(prefix="bind-ch-proxy-verify-") as raw_tmp:
        tmp = Path(raw_tmp)
        certs = tmp / "certs"
        certs.mkdir()

        internal_ca_crt, internal_ca_key = gen_ca(certs, "internal-ca", "Bind Staging Internal CA")
        rogue_ca_crt, rogue_ca_key = gen_ca(certs, "rogue-ca", "Untrusted Rogue CA")
        origin_ca_crt, origin_ca_key = gen_ca(certs, "origin-ca", "Bind Test Origin CA")
        aop_ca_crt, aop_ca_key = gen_ca(certs, "aop-ca", "Bind Test Cloudflare AOP CA")

        origin_crt, origin_key = gen_leaf(
            certs,
            "origin",
            "*.staging.bind.example",
            "DNS:ingest.staging.bind.example,DNS:api.staging.bind.example,DNS:admin.staging.bind.example",
            origin_ca_crt,
            origin_ca_key,
            eku="serverAuth",
        )
        aop_client_crt, aop_client_key = gen_leaf(
            certs,
            "aop-client",
            "cloudflare-aop-client",
            "DNS:cloudflare-aop-client",
            aop_ca_crt,
            aop_ca_key,
            eku="clientAuth",
        )
        envoy_tls_dir = prepare_envoy_tls_dir(tmp, internal_ca_crt, origin_crt, origin_key, aop_ca_crt)

        # 1. Validate unmodified staging fixture render with real Envoy binary
        loader, staging_vars = resolve_staging_vars()
        staging_envoy_yaml = render_role_template(
            loader, staging_vars["staging-app-01"], "envoy", ENVOY_TEMPLATE
        )
        staging_cfg_path = tmp / "envoy-staging.yaml"
        staging_cfg_path.write_text(staging_envoy_yaml)
        run_envoy_validate(envoy_image, staging_cfg_path, envoy_tls_dir)
        print("PASS [1/6]: unmodified staging envoy.yaml passed real `envoy --mode validate`")

        harness = DockerHarness(tmp, envoy_image, node_image, ch_image)
        harness.create_network()
        try:
            net_info = json.loads(run_cmd(["docker", "network", "inspect", harness.network]).stdout)[0]
            subnet_cidr = net_info["IPAM"]["Config"][0]["Subnet"]
            base_octets = subnet_cidr.split("/")[0].split(".")
            ip_prefix = ".".join(base_octets[:3])

            def render_envoy_for(app_ip: str, upstream_ip: str, label: str) -> Path:
                ldr, hvars = resolve_staging_vars(app_vrack_ip=app_ip, data_vrack_ip=upstream_ip)
                rendered = render_role_template(ldr, hvars["staging-app-01"], "envoy", ENVOY_TEMPLATE)
                out = tmp / f"envoy-{label}.yaml"
                out.write_text(rendered)
                return out

            def start_mock(label: str, ip: str, crt: Path, key: Path) -> Path:
                req_log = tmp / f"{label}-requests.jsonl"
                req_log.write_text("")
                os.chmod(req_log, 0o666)
                mock_name = f"bind-mock-{label}-{harness.run_id}"
                run_cmd(
                    [
                        "docker",
                        "run",
                        "-d",
                        "--name",
                        mock_name,
                        "--network",
                        harness.network,
                        "--ip",
                        ip,
                        "-v",
                        f"{harness.mock_script}:/app/server.js:ro",
                        "-v",
                        f"{crt}:/certs/server.crt:ro",
                        "-v",
                        f"{key}:/certs/server.key:ro",
                        "-v",
                        f"{req_log}:/app/requests.jsonl:rw",
                        "-e",
                        "CERT_PATH=/certs/server.crt",
                        "-e",
                        "KEY_PATH=/certs/server.key",
                        "-e",
                        "LOG_PATH=/app/requests.jsonl",
                        "-e",
                        "PORT=8443",
                        node_image,
                        "node",
                        "/app/server.js",
                    ]
                )
                harness.containers.append(mock_name)
                for _ in range(40):
                    if "MOCK_READY 8443" in run_cmd(["docker", "logs", mock_name], check=False).stdout:
                        return req_log
                    time.sleep(0.1)
                raise RuntimeError(f"Mock TLS server {mock_name} failed to start")

            # 2. Live TLS acceptance + method/path/query/credentials preservation
            valid_upstream_ip = f"{ip_prefix}.20"
            valid_envoy_ip = f"{ip_prefix}.30"
            valid_crt, valid_key = gen_leaf(
                certs,
                "valid-ch",
                "staging-data-01.staging.bind.example",
                f"DNS:staging-data-01,IP:{valid_upstream_ip}",
                internal_ca_crt,
                internal_ca_key,
            )
            valid_log = start_mock("valid", valid_upstream_ip, valid_crt, valid_key)
            envoy_valid_cfg = render_envoy_for(valid_envoy_ip, valid_upstream_ip, "valid")
            envoy_valid_name, _ = harness.start_envoy(
                "valid", envoy_valid_cfg, envoy_tls_dir, prealloc_ip=valid_envoy_ip
            )

            query_path = (
                "/?readonly=1&SQL_bind_project=42&quota_key=42"
                "&param_from_ns=1795708800000000000&param_limit=100"
            )
            sql_body = "SELECT ts_ns, rec_seq, body FROM bind.logs WHERE ts_ns >= {from_ns:Int64} FORMAT JSONEachRow"
            post_res = harness.probe_from_container_net(
                envoy_valid_name,
                {
                    "protocol": "http",
                    "host": "127.0.0.1",
                    "port": 18123,
                    "method": "POST",
                    "path": query_path,
                    "headers": {
                        "X-ClickHouse-User": "bind_dash",
                        "X-ClickHouse-Key": "dash-test-secret-01",
                        "Content-Type": "text/plain; charset=utf-8",
                    },
                    "body": sql_body,
                },
            )
            assert post_res.get("status") == 200, f"Expected 200 over valid TLS, got: {post_res}"
            echo = json.loads(post_res["body"])
            assert echo["method"] == "POST"
            assert echo["url"] == query_path
            assert echo["headers"].get("x-clickhouse-user") == "bind_dash"
            assert echo["headers"].get("x-clickhouse-key") == "dash-test-secret-01"
            assert echo["body"] == sql_body

            get_res = harness.probe_from_container_net(
                envoy_valid_name,
                {"protocol": "http", "host": "127.0.0.1", "port": 18123, "method": "GET", "path": "/ping"},
            )
            assert get_res.get("status") == 200, f"Expected 200 on GET /ping, got: {get_res}"
            get_echo = json.loads(get_res["body"])
            assert get_echo["method"] == "GET" and get_echo["url"] == "/ping"

            valid_stats = harness.envoy_ssl_stats(envoy_valid_name)
            assert valid_stats.get("cluster.clickhouse_logs_upstream.ssl.handshake", 0) >= 1, valid_stats
            assert valid_stats.get("cluster.clickhouse_logs_upstream.ssl.fail_verify_error", 0) == 0, valid_stats
            assert valid_stats.get("cluster.clickhouse_logs_upstream.ssl.fail_verify_san", 0) == 0, valid_stats
            print(
                "PASS [2/6]: valid shared CA + matching IP SAN accepted (ssl.handshake>=1); "
                "method, path, query, body, and ClickHouse credentials preserved"
            )

            # 3. Loopback-only binding & public ingress isolation
            bridge_probe = harness.probe_from_bridge(
                {"mode": "tcp_probe", "host": valid_envoy_ip, "port": 18123}
            )
            assert bridge_probe.get("connected") is False, (
                f"clickhouse_logs_loopback must NOT accept non-loopback traffic: {bridge_probe}"
            )

            before_count = len([ln for ln in valid_log.read_text().splitlines() if ln.strip()])
            for pub_host in ("api.staging.bind.example", "ingest.staging.bind.example", "admin.staging.bind.example"):
                pub_res = harness.probe_from_container_net(
                    envoy_valid_name,
                    {
                        "protocol": "https",
                        "host": "127.0.0.1",
                        "port": 443,
                        "method": "POST",
                        "path": "/?readonly=1&SQL_bind_project=42",
                        "headers": {"Host": pub_host, "X-ClickHouse-User": "bind_dash"},
                        "ca": "/probe-certs/origin-ca.crt",
                        "cert": "/probe-certs/aop-client.crt",
                        "key": "/probe-certs/aop-client.key",
                        "servername": pub_host,
                    },
                    extra_mounts=[
                        f"{origin_ca_crt}:/probe-certs/origin-ca.crt:ro",
                        f"{aop_client_crt}:/probe-certs/aop-client.crt:ro",
                        f"{aop_client_key}:/probe-certs/aop-client.key:ro",
                    ],
                )
                assert pub_res.get("status") == 404, (
                    f"Public ingress {pub_host} on / must return 404, got: {pub_res}"
                )
            after_count = len([ln for ln in valid_log.read_text().splitlines() if ln.strip()])
            assert after_count == before_count, "Public ingress must never reach ClickHouse upstream"
            print("PASS [3/6]: loopback-only binding enforced and public ingress isolated from ClickHouse")

            def assert_tls_rejected(
                label: str,
                upstream_ip: str,
                envoy_ip: str,
                crt: Path,
                key: Path,
                expected_stat: str,
            ) -> None:
                req_log = start_mock(label, upstream_ip, crt, key)
                cfg = render_envoy_for(envoy_ip, upstream_ip, label)
                envoy_name, _ = harness.start_envoy(label, cfg, envoy_tls_dir, prealloc_ip=envoy_ip)
                res = harness.probe_from_container_net(
                    envoy_name,
                    {
                        "protocol": "http",
                        "host": "127.0.0.1",
                        "port": 18123,
                        "method": "POST",
                        "path": "/?readonly=1&SQL_bind_project=42",
                        "headers": {
                            "X-ClickHouse-User": "bind_dash",
                            "X-ClickHouse-Key": "must-not-be-sent-on-tls-failure",
                        },
                        "body": "SELECT 1",
                    },
                )
                assert res.get("status") == 503, f"{label}: expected 503 TLS rejection, got: {res}"
                stats = harness.envoy_ssl_stats(envoy_name)
                assert stats.get(expected_stat, 0) >= 1, (
                    f"{label}: expected {expected_stat} >= 1 in Envoy stats, got: {stats}"
                )
                assert stats.get("cluster.clickhouse_logs_upstream.ssl.handshake", 0) == 0, (
                    f"{label}: expected 0 completed TLS handshakes, got: {stats}"
                )
                leaked = [ln for ln in req_log.read_text().splitlines() if ln.strip()]
                assert leaked == [], f"{label}: upstream MUST NOT receive HTTP request on TLS failure: {leaked}"

            # 4. Wrong issuer (rogue CA + self-signed placeholder cert), matching IP SAN
            rogue_ip, rogue_envoy_ip = f"{ip_prefix}.21", f"{ip_prefix}.31"
            rogue_crt, rogue_key = gen_leaf(
                certs,
                "rogue-issuer",
                "staging-data-01.staging.bind.example",
                f"DNS:staging-data-01,IP:{rogue_ip}",
                rogue_ca_crt,
                rogue_ca_key,
            )
            assert_tls_rejected(
                "wrong-ca",
                rogue_ip,
                rogue_envoy_ip,
                rogue_crt,
                rogue_key,
                "cluster.clickhouse_logs_upstream.ssl.fail_verify_error",
            )

            self_ip, self_envoy_ip = f"{ip_prefix}.22", f"{ip_prefix}.32"
            self_crt, self_key = gen_self_signed(
                certs,
                "self-signed-placeholder",
                "staging-data-01.staging.bind.example",
                f"DNS:staging-data-01,IP:{self_ip}",
            )
            assert_tls_rejected(
                "self-signed",
                self_ip,
                self_envoy_ip,
                self_crt,
                self_key,
                "cluster.clickhouse_logs_upstream.ssl.fail_verify_error",
            )
            print(
                "PASS [4/6]: wrong issuer (rogue CA and self-signed cert) rejected with 503, "
                "ssl.fail_verify_error>=1, ssl.handshake==0, and 0 leaked requests"
            )

            # 5. Wrong SAN (trusted internal CA, wrong IP SAN + DNS-only SAN)
            wrong_san_ip, wrong_san_envoy_ip = f"{ip_prefix}.23", f"{ip_prefix}.33"
            wrong_san_crt, wrong_san_key = gen_leaf(
                certs,
                "wrong-ip-san",
                "staging-app-01.staging.bind.example",
                f"DNS:staging-app-01,IP:{ip_prefix}.99",
                internal_ca_crt,
                internal_ca_key,
            )
            assert_tls_rejected(
                "wrong-ip-san",
                wrong_san_ip,
                wrong_san_envoy_ip,
                wrong_san_crt,
                wrong_san_key,
                "cluster.clickhouse_logs_upstream.ssl.fail_verify_san",
            )

            dns_only_ip, dns_only_envoy_ip = f"{ip_prefix}.24", f"{ip_prefix}.34"
            dns_only_crt, dns_only_key = gen_leaf(
                certs,
                "dns-only-san",
                "staging-data-01.staging.bind.example",
                "DNS:staging-data-01",
                internal_ca_crt,
                internal_ca_key,
            )
            assert_tls_rejected(
                "dns-only-san",
                dns_only_ip,
                dns_only_envoy_ip,
                dns_only_crt,
                dns_only_key,
                "cluster.clickhouse_logs_upstream.ssl.fail_verify_san",
            )
            print(
                "PASS [5/6]: wrong SAN (wrong IP SAN and DNS-only SAN under trusted CA) rejected with 503, "
                "ssl.fail_verify_san>=1, ssl.handshake==0, and 0 leaked requests"
            )

            # 6. Real ClickHouse 26.3.72.6 HTTPS + bind_dash read-role enforcement through rendered Envoy
            ch_ip, ch_envoy_ip = f"{ip_prefix}.25", f"{ip_prefix}.35"
            ch_crt, ch_key = gen_leaf(
                certs,
                "clickhouse-leaf",
                "staging-data-01.staging.bind.example",
                f"DNS:staging-data-01,IP:{ch_ip}",
                internal_ca_crt,
                internal_ca_key,
            )
            ch_tls_dir = tmp / "ch_tls"
            ch_tls_dir.mkdir()
            shutil.copy(internal_ca_crt, ch_tls_dir / "internal-ca.crt")
            shutil.copy(ch_crt, ch_tls_dir / "host.crt")
            shutil.copy(ch_key, ch_tls_dir / "host.key")
            for p in ch_tls_dir.iterdir():
                os.chmod(p, 0o644)

            ch_conf_dir = tmp / "ch_conf"
            ch_conf_dir.mkdir()
            ch_users_dir = tmp / "ch_users"
            ch_users_dir.mkdir()

            ch_ldr, ch_hvars = resolve_staging_vars(app_vrack_ip=ch_envoy_ip, data_vrack_ip=ch_ip)
            ch_data_vars = ch_hvars["staging-data-01"]
            (ch_conf_dir / "10-network-tls.xml").write_text(
                render_role_template(
                    ch_ldr,
                    ch_data_vars,
                    "clickhouse",
                    ROLES_DIR / "clickhouse" / "templates" / "10-network-tls.xml.j2",
                    extra_vars={"clickhouse_data_dir": "/var/lib/clickhouse"},
                )
            )
            (ch_conf_dir / "40-metrics.xml").write_text(
                render_role_template(
                    ch_ldr,
                    ch_data_vars,
                    "clickhouse",
                    ROLES_DIR / "clickhouse" / "templates" / "40-metrics.xml.j2",
                )
            )
            admin_pw = f"admin-{secrets.token_hex(8)}"
            dash_pw = f"dash-{secrets.token_hex(8)}"
            (ch_users_dir / "50-test-profiles.xml").write_text(
                textwrap.dedent(
                    f"""\
                    <?xml version="1.0"?>
                    <clickhouse>
                        <profiles>
                            <bind_dash>
                                <readonly>0</readonly>
                                <max_execution_time>10</max_execution_time>
                                <max_result_rows>5000</max_result_rows>
                                <constraints>
                                    <max_execution_time><const/></max_execution_time>
                                    <max_result_rows><const/></max_result_rows>
                                </constraints>
                            </bind_dash>
                        </profiles>
                        <users>
                            <admin>
                                <password>{admin_pw}</password>
                                <networks><ip>::/0</ip></networks>
                                <profile>default</profile>
                                <quota>default</quota>
                                <access_management>1</access_management>
                            </admin>
                        </users>
                    </clickhouse>
                    """
                )
            )
            (ch_conf_dir / "client.xml").write_text(
                textwrap.dedent(
                    """\
                    <?xml version="1.0"?>
                    <config>
                        <openSSL>
                            <client>
                                <caConfig>/etc/bind/tls/internal-ca.crt</caConfig>
                                <loadDefaultCAFile>false</loadDefaultCAFile>
                                <invalidCertificateHandler>
                                    <name>RejectCertificateHandler</name>
                                </invalidCertificateHandler>
                            </client>
                        </openSSL>
                    </config>
                    """
                )
            )

            ch_name = f"bind-ch-tls-{harness.run_id}"
            run_cmd(
                [
                    "docker",
                    "run",
                    "-d",
                    "--name",
                    ch_name,
                    "--network",
                    harness.network,
                    "--ip",
                    ch_ip,
                    "-v",
                    f"{ch_tls_dir}:/etc/bind/tls:ro",
                    "-v",
                    f"{ch_conf_dir / '10-network-tls.xml'}:/etc/clickhouse-server/config.d/10-network-tls.xml:ro",
                    "-v",
                    f"{ch_conf_dir / '40-metrics.xml'}:/etc/clickhouse-server/config.d/40-metrics.xml:ro",
                    "-v",
                    f"{ch_users_dir / '50-test-profiles.xml'}:/etc/clickhouse-server/users.d/50-test-profiles.xml:ro",
                    "-v",
                    f"{ch_conf_dir / 'client.xml'}:/etc/clickhouse-client/config.xml:ro",
                    ch_image,
                ]
            )
            harness.containers.append(ch_name)

            bootstrap_sql = textwrap.dedent(
                f"""\
                CREATE DATABASE IF NOT EXISTS bind;
                CREATE TABLE bind.logs (
                    project_id UInt32,
                    ts_ns Int64,
                    rec_seq UInt64,
                    body String
                ) ENGINE = MergeTree() ORDER BY (project_id, ts_ns, rec_seq);
                INSERT INTO bind.logs VALUES
                    (1, 1795708800000000001, 1, 'project-1-line'),
                    (2, 1795708800000000002, 2, 'project-2-secret');
                CREATE ROLE bind_dash_role;
                GRANT SELECT ON bind.logs TO bind_dash_role;
                CREATE ROW POLICY bind_logs_tenant ON bind.logs
                    USING project_id = toUInt32(getSetting('SQL_bind_project'))
                    TO bind_dash_role;
                CREATE USER bind_dash IDENTIFIED WITH sha256_password BY '{dash_pw}'
                    SETTINGS PROFILE bind_dash
                    DEFAULT ROLE bind_dash_role;
                """
            )
            ready = False
            last_err = ""
            for _ in range(60):
                probe = subprocess.run(
                    [
                        "docker",
                        "exec",
                        ch_name,
                        "clickhouse-client",
                        "--config-file",
                        "/etc/clickhouse-client/config.xml",
                        "--host",
                        ch_ip,
                        "--port",
                        "9440",
                        "--secure",
                        "--user",
                        "admin",
                        "--password",
                        admin_pw,
                        "--query",
                        "SELECT 1",
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if probe.returncode == 0:
                    ready = True
                    break
                last_err = probe.stderr
                time.sleep(0.25)
            assert ready, (
                f"ClickHouse TLS container failed to start:\nprobe_stderr={last_err}\n"
                f"logs={run_cmd(['docker', 'logs', ch_name], check=False).stderr}"
            )

            run_cmd(
                [
                    "docker",
                    "exec",
                    "-i",
                    ch_name,
                    "clickhouse-client",
                    "--config-file",
                    "/etc/clickhouse-client/config.xml",
                    "--host",
                    ch_ip,
                    "--port",
                    "9440",
                    "--secure",
                    "--user",
                    "admin",
                    "--password",
                    admin_pw,
                    "--multiquery",
                ],
                input_text=bootstrap_sql,
            )

            envoy_ch_cfg = render_envoy_for(ch_envoy_ip, ch_ip, "clickhouse")
            envoy_ch_name, _ = harness.start_envoy("clickhouse", envoy_ch_cfg, envoy_tls_dir, prealloc_ip=ch_envoy_ip)

            # 6a. Authorized read as bind_dash for project 1
            ch_read = harness.probe_from_container_net(
                envoy_ch_name,
                {
                    "protocol": "http",
                    "host": "127.0.0.1",
                    "port": 18123,
                    "method": "POST",
                    "path": "/?readonly=1&SQL_bind_project=1&quota_key=1",
                    "headers": {
                        "X-ClickHouse-User": "bind_dash",
                        "X-ClickHouse-Key": dash_pw,
                    },
                    "body": "SELECT project_id, body FROM bind.logs FORMAT JSONEachRow",
                },
            )
            assert ch_read.get("status") == 200, f"Authorized ClickHouse read failed: {ch_read}"
            rows = [json.loads(line) for line in ch_read["body"].strip().splitlines()]
            assert rows == [{"project_id": 1, "body": "project-1-line"}], f"Row policy leak or mismatch: {rows}"

            # 6b. Unauthenticated request must be rejected by ClickHouse (Envoy injects no credentials)
            ch_unauth = harness.probe_from_container_net(
                envoy_ch_name,
                {
                    "protocol": "http",
                    "host": "127.0.0.1",
                    "port": 18123,
                    "method": "POST",
                    "path": "/?readonly=1&SQL_bind_project=1",
                    "body": "SELECT 1",
                },
            )
            assert ch_unauth.get("status") in (401, 403), f"Expected 401/403 without credentials, got: {ch_unauth}"

            # 6c. Write attempt as bind_dash must be rejected (ACCESS_DENIED or READONLY)
            ch_write = harness.probe_from_container_net(
                envoy_ch_name,
                {
                    "protocol": "http",
                    "host": "127.0.0.1",
                    "port": 18123,
                    "method": "POST",
                    "path": "/?readonly=1&SQL_bind_project=1",
                    "headers": {
                        "X-ClickHouse-User": "bind_dash",
                        "X-ClickHouse-Key": dash_pw,
                    },
                    "body": "INSERT INTO bind.logs VALUES (1, 1795708800000000009, 9, 'forbidden')",
                },
            )
            assert ch_write.get("status") in (403, 500), f"Expected 403/500 on write attempt, got: {ch_write}"
            assert "ACCESS_DENIED" in ch_write.get("body", "") or "READONLY" in ch_write.get("body", ""), ch_write

            # 6d. SETTINGS SQL_bind_project override under readonly=1 must be rejected
            ch_override = harness.probe_from_container_net(
                envoy_ch_name,
                {
                    "protocol": "http",
                    "host": "127.0.0.1",
                    "port": 18123,
                    "method": "POST",
                    "path": "/?readonly=1&SQL_bind_project=1",
                    "headers": {
                        "X-ClickHouse-User": "bind_dash",
                        "X-ClickHouse-Key": dash_pw,
                    },
                    "body": "SELECT project_id, body FROM bind.logs SETTINGS SQL_bind_project = 2 FORMAT JSONEachRow",
                },
            )
            assert ch_override.get("status") in (403, 500), (
                f"Expected 403/500 on readonly setting override, got: {ch_override}"
            )
            assert "readonly" in ch_override.get("body", "").lower(), f"Expected readonly error: {ch_override}"

            # 6e. Missing SQL_bind_project must fail
            ch_missing_proj = harness.probe_from_container_net(
                envoy_ch_name,
                {
                    "protocol": "http",
                    "host": "127.0.0.1",
                    "port": 18123,
                    "method": "POST",
                    "path": "/?readonly=1",
                    "headers": {
                        "X-ClickHouse-User": "bind_dash",
                        "X-ClickHouse-Key": dash_pw,
                    },
                    "body": "SELECT project_id, body FROM bind.logs FORMAT JSONEachRow",
                },
            )
            assert ch_missing_proj.get("status", 200) >= 400, (
                f"Expected error when SQL_bind_project is absent, got: {ch_missing_proj}"
            )
            ch_stats = harness.envoy_ssl_stats(envoy_ch_name)
            assert ch_stats.get("cluster.clickhouse_logs_upstream.ssl.handshake", 0) >= 1, ch_stats
            assert ch_stats.get("cluster.clickhouse_logs_upstream.ssl.fail_verify_error", 0) == 0, ch_stats
            assert ch_stats.get("cluster.clickhouse_logs_upstream.ssl.fail_verify_san", 0) == 0, ch_stats
            print(
                "PASS [6/6]: ClickHouse 26.3.72.6 HTTPS over rendered Envoy enforced bind_dash "
                "read-only role, tenant row policy, readonly=1 setting lock, and credential pass-through"
            )
        finally:
            harness.cleanup()

    print("ALL CHECKS PASSED: rendered Envoy ClickHouse logs loopback proxy verified end-to-end.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
