#!/usr/bin/env python3
"""Compile and run the logs v0 witness against a new loopback-only fixture."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[4]
FIXTURE = Path(__file__).resolve().parent
IMAGE = "clickhouse/clickhouse-server@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7"
VERSION = "26.3.72.6"


def run(*args, input=None, env=None):
    return subprocess.run(args, input=input, env=env, text=True, check=True,
                          stdout=subprocess.PIPE, timeout=120).stdout.strip()


def docker(*args, **kwargs):
    return run("docker", *args, **kwargs)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def fixture_port(container):
    state = json.loads(docker("inspect", container))[0]
    require(not state["HostConfig"]["Privileged"], "fixture must not be privileged")
    requested = state["HostConfig"]["PortBindings"]
    observed = state["NetworkSettings"]["Ports"]
    require(set(requested) == {"8123/tcp"} and
            len(requested["8123/tcp"]) == 1 and
            requested["8123/tcp"][0]["HostIp"] == "127.0.0.1",
            f"unexpected requested bindings: {requested}")
    published = {key: value for key, value in observed.items() if value}
    require(set(published) == {"8123/tcp"} and
            len(published["8123/tcp"]) == 1 and
            published["8123/tcp"][0]["HostIp"] == "127.0.0.1",
            f"unexpected observed bindings: {observed}")
    port = published["8123/tcp"][0]["HostPort"]
    require(port.isdecimal() and 1 <= int(port) <= 65535, "invalid fixture port")
    require(docker("port", container) == f"8123/tcp -> 127.0.0.1:{port}",
            "docker port disagrees with inspected loopback binding")
    print(f"Verified requested {requested}, observed {published}", flush=True)
    return port


def sql(container, statement, user="default"):
    return docker("exec", "-i", container, "clickhouse-client", "--host", "127.0.0.1",
                  "--user", user, "--multiquery", input=statement)


def ready(container):
    for _ in range(60):
        try:
            version = subprocess.run(
                ["docker", "exec", container, "clickhouse-client", "--host", "127.0.0.1",
                 "--query", "SELECT version()"], capture_output=True, text=True, timeout=5)
            if version.returncode == 0:
                require(version.stdout.strip() == VERSION, "unexpected ClickHouse version")
                return
        except subprocess.TimeoutExpired:
            pass
        time.sleep(1)
    raise RuntimeError("disposable ClickHouse did not start")


def seed(container):
    sql(container, "CREATE DATABASE bind")
    # Read witness only: use the canonical table and access-control migrations.
    # The materialized rollup view is not needed for this logs-only fixture;
    # its execution and definer provisioning are outside T1.8.4.
    directory = ROOT / "db/migrations/clickhouse"
    for ordinal in [1, 2, 3, 4, *range(6, 29)]:
        (migration,) = directory.glob(f"202611260000{ordinal:02d}_*.sql")
        sql(container, f"USE bind;\n{migration.read_text()}")
    sql(container, "CREATE USER logs_seed IDENTIFIED WITH no_password;"
                   "GRANT bind_load_role TO logs_seed;"
                   "SET DEFAULT ROLE bind_load_role TO logs_seed;"
                   "CREATE USER logs_fixture IDENTIFIED WITH sha256_password BY 'logs_fixture_local';"
                   "GRANT bind_chat_role TO logs_fixture;"
                   "SET DEFAULT ROLE bind_chat_role TO logs_fixture")
    base = int(sql(container, "SELECT toUnixTimestamp64Nano(now64(9)) - 60000000000"))
    records = [
        (101, 0, 101, 'prod', 'web', 'v1', 9, 0, 'request complete', 30),
        (101, 1, 102, 'prod', 'api', 'v1', 9, 11, 'request complete', 30),
        (101, 1, 103, 'prod', 'api', 'v2', 17, 11, 'timeout restart', 30),
        (101, 3, 18446744073709551615, 'prod', 'api', 'v1', 18, 12, 'restart after timeout', 30),
        (202, 0, 201, 'prod', 'web', 'v1', 9, 0, 'request complete', 30),
        (202, 1, 202, 'prod', 'api', 'v1', 17, 11, 'timeout restart', 30),
        (202, 3, 203, 'prod', 'api', 'v2', 18, 12, 'restart after timeout', 30),
        (101, 4, 104, 'prod', 'api', 'v1', 17, 11, 'expired request', 0),
        (101, 5, 105, 'prod', 'api', 'v1', 17, 11, 'outside window', 30),
    ]
    # A separate history window covers the actual 200-row page cap.
    records.extend((101, 100 + i, 1000 + i, 'prod', 'batch', 'v1', 9, 0,
                    'batch complete', 30) for i in range(201))
    tuples = [f"({p}, '{e}', '{s}', '{r}', fromUnixTimestamp64Nano({base+offset}), "
              f"now64(3), {severity}, {template}, '{body}', {seq}, {retention})"
              for p, offset, seq, e, s, r, severity, template, body, retention in records]
    sql(container, "INSERT INTO bind.logs (project_id,env,service,release,ts,ingest_ts,"
                   "severity,template_id,body,rec_seq,retention_days) VALUES " + ",\n".join(tuples), user="logs_seed")
    print(f"Seeded {len(records)} ordinary synthetic records in two projects", flush=True)
    return str(base)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--meshc", required=True, type=Path)
    args = parser.parse_args()
    meshc = args.meshc.resolve(strict=True)
    # No remote Docker endpoint, inherited fixture address or credentials.
    require(not os.environ.get("DOCKER_HOST") and not os.environ.get("DOCKER_CONTEXT"),
            "run with the local default Docker context")
    host = json.loads(docker("context", "inspect", "--format", "{{json .Endpoints.docker.Host}}"))
    require(host.startswith("unix:///"), "Docker endpoint must be a local Unix socket")
    with tempfile.TemporaryDirectory(prefix="bind-logs-v0-") as temp:
        binary = Path(temp) / "logs-fixture"
        subprocess.run([str(meshc), "build", str(FIXTURE), "--output", str(binary)],
                       cwd=ROOT, check=True, timeout=300)
        # An explicit local fixture with the actual canonical server config and migration DDL.
        name = "bind-logs-v0-" + uuid.uuid4().hex
        container = docker("run", "--detach", "--pull", "never", "--name", name,
                           "--publish", "127.0.0.1::8123", "--env", "CLICKHOUSE_SKIP_USER_SETUP=1",
                           "--ulimit", "nofile=262144:262144",
                           "--mount", f"type=bind,src={ROOT / 'infra/local/clickhouse/config.d/bind-local.xml'},dst=/etc/clickhouse-server/config.d/bind-local.xml,readonly",
                           "--mount", f"type=bind,src={ROOT / 'infra/local/clickhouse/users.d/bind-local.xml'},dst=/etc/clickhouse-server/users.d/bind-local.xml,readonly",
                           IMAGE)
        try:
            port = fixture_port(container)
            ready(container)
            base = seed(container)
            require(fixture_port(container) == port, "fixture binding changed before read")
            # Remove proxy overrides rather than allowing the local read to go via a proxy.
            env = {key: value for key, value in os.environ.items() if not key.lower().endswith("_proxy")}
            env.update(BIND_LOGS_FIXTURE_PORT=port, BIND_LOGS_FIXTURE_BASE_NS=base)
            subprocess.run([str(binary)], cwd=ROOT, env=env, check=True, timeout=90)
        finally:
            docker("rm", "-f", "-v", container)


if __name__ == "__main__":
    main()
