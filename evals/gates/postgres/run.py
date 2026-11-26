#!/usr/bin/env python3
import argparse
import math
import os
import re
import secrets
import signal
import subprocess
import tempfile
import time
from pathlib import Path
from urllib.parse import quote


TRANSACTIONS = 200
GATE = Path(__file__).resolve().parent

START_POSTGRES = """
install -o postgres -g postgres -m 600 /bind-gate/server.key /tmp/server.key
install -m 644 /bind-gate/server.crt /tmp/server.crt
install -m 644 /bind-gate/pg_hba.conf /tmp/pg_hba.conf
exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tmp/server.crt \
  -c ssl_key_file=/tmp/server.key -c hba_file=/tmp/pg_hba.conf \
  -c max_connections=210 -c password_encryption=scram-sha-256
"""


def command(*args, timeout=30, env=None, input_text=None):
    return subprocess.run(
        args, timeout=timeout, env=env, input=input_text, capture_output=True, text=True
    )


def checked(*args, **kwargs):
    result = command(*args, **kwargs)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited {result.returncode}\n{result.stdout}{result.stderr}")
    return result.stdout.strip()


def make_certificates(work):
    server = work / "server"
    server.mkdir()
    for ca in ("gate-ca", "unrelated-ca"):
        checked(
            "openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-days", "2", "-subj", f"/CN=Bind PostgreSQL {ca}",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign",
            "-keyout", work / f"{ca}.key", "-out", work / f"{ca}.crt",
        )
    checked(
        "openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
        "-subj", "/CN=Bind PostgreSQL gate", "-keyout", server / "server.key",
        "-out", work / "server.csr",
    )
    extensions = work / "server.ext"
    extensions.write_text(
        "basicConstraints=critical,CA:FALSE\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\n"
        "extendedKeyUsage=serverAuth\n"
        "subjectAltName=IP:127.0.0.1\n"
    )
    checked(
        "openssl", "x509", "-req", "-days", "2", "-sha256", "-CAcreateserial",
        "-CA", work / "gate-ca.crt", "-CAkey", work / "gate-ca.key",
        "-in", work / "server.csr", "-extfile", extensions, "-out", server / "server.crt",
    )
    return server


def start_postgres(container, image, server):
    (server / "password").write_text(secrets.token_hex(24))
    (server / "pg_hba.conf").write_text(
        "local   all        postgres   peer\n"
        "hostssl bind_gate  bind_gate  all   scram-sha-256\n"
        "hostnossl all      all        all   reject\n"
    )
    checked(
        "docker", "create", "--pull=never", "--name", container,
        "--publish", "127.0.0.1::5432", "--env", "POSTGRES_PASSWORD_FILE=/bind-gate/password",
        "--entrypoint", "/bin/bash", image, "-ec", START_POSTGRES,
    )
    checked("docker", "cp", server, f"{container}:/bind-gate")
    checked("docker", "start", container)
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        # The image starts a temporary server during initdb. Wait for the final server.
        ready = command(
            "docker", "exec", "--user", "postgres", container, "sh", "-ec",
            'test "$(cat /proc/1/comm)" = postgres; exec "$@"', "sh",
            "psql", "-XAtw", "-d", "postgres", "-c", "SHOW server_version_num",
            timeout=10,
        )
        if ready.returncode == 0:
            version = int(ready.stdout.strip())
            if version // 10_000 != 18:
                raise RuntimeError(f"expected PostgreSQL 18, got server_version_num={version}")
            break
        if checked("docker", "inspect", "--format", "{{.State.Running}}", container) != "true":
            raise RuntimeError(f"PostgreSQL exited during startup\n{checked('docker', 'logs', container)}")
        time.sleep(0.25)
    else:
        raise RuntimeError("PostgreSQL did not become ready within 90 seconds")

    published = checked("docker", "port", container, "5432/tcp")
    match = re.fullmatch(r"127\.0\.0\.1:(\d+)", published)
    if not match:
        raise RuntimeError(f"expected one loopback port, got {published!r}")
    return match[1]


def psql(container, db, sql):
    return checked(
        "docker", "exec", "--interactive", "--user", "postgres", container,
        "psql", "-XAtw", "--set", "ON_ERROR_STOP=1", "--dbname", db, input_text=sql,
    )


def mesh(binary, url, *, probe=False):
    return command(
        binary, timeout=180,
        env={**os.environ, "BIND_POSTGRES_GATE_URL": url, "BIND_POSTGRES_GATE_PROBE": str(int(probe))},
    )


def url_for(host, port, password, ca=None):
    base = f"postgres://bind_gate:{password}@{host}:{port}/bind_gate"
    if ca is None:
        return f"{base}?sslmode=disable"
    return f"{base}?sslmode=verify-full&sslrootcert={quote(str(ca), safe='')}"


def verify_tls_controls(binary, work, port, password):
    ca = work / "gate-ca.crt"
    controls = (
        ("untrusted CA", url_for("127.0.0.1", port, password, work / "unrelated-ca.crt"),
         "UnknownIssuer"),
        ("wrong server name", url_for("localhost", port, password, ca),
         'certificate not valid for name "localhost"'),
        ("wrong SCRAM password", url_for("127.0.0.1", port, secrets.token_hex(24), ca),
         "password authentication failed"),
        ("plaintext", url_for("127.0.0.1", port, password), "pg_hba.conf rejects connection"),
    )
    for label, url, expected in controls:
        result = mesh(binary, url, probe=True)
        if (
            result.returncode != 1
            or not result.stdout.startswith("FAIL pool open: ")
            or expected not in result.stdout
        ):
            raise RuntimeError(
                f"{label} control did not fail as expected\n{result.stdout}{result.stderr}"
            )
        print(f"PASS rejected {label}", flush=True)


def verify_receipts(output):
    expected = (
        f"OPEN backends={TRANSACTIONS} transactions={TRANSACTIONS} tls={TRANSACTIONS} "
        f"write_xids={TRANSACTIONS} visible_rows=0"
    )
    lines = output.splitlines()
    if lines[:1] != [expected]:
        raise RuntimeError(f"expected {expected!r}, got {lines[:1]}")

    timings = {}
    for line in lines[1:]:
        commit = re.fullmatch(r"COMMIT (\d+) (\d+) (\d+)", line)
        if not commit:
            raise RuntimeError(f"unexpected Mesh output: {line!r}")
        worker, elapsed, excluding_barrier = map(int, commit.groups())
        if worker in timings or not 0 < excluding_barrier <= elapsed:
            raise RuntimeError(f"invalid transaction receipt: {line!r}")
        timings[worker] = elapsed, excluding_barrier
    if timings.keys() != set(range(1, TRANSACTIONS + 1)):
        raise RuntimeError(
            f"expected commit receipts for IDs 1 through {TRANSACTIONS}, got {len(timings)} receipts"
        )
    print(lines[0])
    return timings.values()


def print_latency(label, samples):
    ordered = sorted(samples)
    percentiles = []
    for percentile in (50, 95, 99):
        rank = math.ceil(percentile * len(ordered) / 100)
        percentiles.append(f"p{percentile}={ordered[rank - 1] / 1_000_000:.3f}ms")
    print(f"{label} {' '.join(percentiles)} max={ordered[-1] / 1_000_000:.3f}ms")


def run_gate(meshc, image, work):
    binary = work / "postgres-gate"
    print(checked(meshc, "--version"), flush=True)
    checked(meshc, "build", GATE, "--opt-level", "2", "--output", binary, timeout=180)
    server = make_certificates(work)
    container = f"bind-postgres-gate-{secrets.token_hex(8)}"
    try:
        port = start_postgres(container, image, server)
        print(psql(container, "postgres", "SHOW server_version;"), flush=True)
        password = secrets.token_hex(24)
        psql(container, "postgres", f"""
            CREATE ROLE bind_gate LOGIN PASSWORD '{password}';
            CREATE DATABASE bind_gate OWNER bind_gate;
        """)
        psql(container, "bind_gate", """
            SET ROLE bind_gate;
            CREATE TABLE gate_writes (id integer PRIMARY KEY);
        """)

        verify_tls_controls(binary, work, port, password)
        result = mesh(binary, url_for("127.0.0.1", port, password, work / "gate-ca.crt"))
        if result.returncode or result.stderr:
            raise RuntimeError(f"Mesh exited {result.returncode}\n{result.stdout}{result.stderr}")
        timings = verify_receipts(result.stdout)
        persisted = psql(container, "bind_gate", f"""
            SELECT count(*), coalesce(array_agg(id ORDER BY id) =
                ARRAY(SELECT generate_series(1, {TRANSACTIONS})), false)
            FROM gate_writes;
        """)
        if persisted != f"{TRANSACTIONS}|t":
            raise RuntimeError(f"expected exactly rows 1 through {TRANSACTIONS}, got {persisted!r}")

        elapsed, excluding_barrier = zip(*timings)
        print_latency("Transaction latency including barrier", elapsed)
        print_latency("Transaction latency excluding barrier", excluding_barrier)
    finally:
        removed = command("docker", "rm", "--force", "--volumes", container)
        if removed.returncode and "No such container" not in removed.stderr:
            raise RuntimeError(f"could not remove {container}\n{removed.stderr}")

    print(f"PASS attempted={TRANSACTIONS} committed={len(elapsed)} persisted={TRANSACTIONS} errors=0")


def interrupt(_signum, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description="Run the isolated Bind PostgreSQL 18 gate.")
    parser.add_argument("--meshc", default="meshc", help="path to the pinned Mesh compiler")
    parser.add_argument("--image", default="postgres:18", help="locally available PostgreSQL 18 Docker image")
    args = parser.parse_args()

    os.umask(0o077)
    signal.signal(signal.SIGTERM, interrupt)
    try:
        with tempfile.TemporaryDirectory(prefix="bind-postgres-gate-") as work:
            run_gate(args.meshc, args.image, Path(work))
    except (RuntimeError, OSError, subprocess.TimeoutExpired, KeyboardInterrupt) as error:
        parser.exit(1, f"FAIL {error or 'interrupted'}\n")


if __name__ == "__main__":
    main()
