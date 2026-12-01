#!/usr/bin/env python3
"""Qualify bind-session with native Mesh and a disposable local PostgreSQL.

This is the opt-in integration driver, not the hermetic Mesh test runner.
Run only on an isolated test runner: Mesh at the target revision binds its
HTTP listener to all interfaces. Clients and PostgreSQL use loopback.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time


FIXTURE = Path(__file__).resolve().parent
MIGRATIONS = FIXTURE.parents[2] / "db" / "migrations" / "postgres"
ACCOUNTS = MIGRATIONS / "20261126193942_accounts.up.sql"
ATTEMPTS = MIGRATIONS / "20261126200440_sign_in_attempts"
MESH_REVISION = "f8050490b4c5729505fa6028deaa2dd2607fb789"
APP_ORIGIN = "https://app.bind.test"


def require_migrations():
    paths = (ACCOUNTS, ATTEMPTS.with_suffix(".up.sql"), ATTEMPTS.with_suffix(".down.sql"))
    missing = [str(path.relative_to(FIXTURE.parents[2])) for path in paths if not path.is_file()]
    if missing:
        raise RuntimeError("canonical migrations missing: " + ", ".join(missing))


def require_compiler(meshc, revision):
    if re.fullmatch(r"[0-9a-f]{40}", revision) is None:
        raise RuntimeError("Mesh revision must be an exact 40-character Git SHA")
    version = subprocess.check_output([meshc, "--version"], text=True, timeout=15).strip()
    if f"(git {revision})" not in version:
        raise RuntimeError(f"Mesh compiler does not identify required revision {revision}")
    print(version)


def wait_until(probe, description):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        if probe():
            return
        time.sleep(0.1)
    raise RuntimeError(f"timed out waiting for {description}")


def available_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def verify_http(binary, env):
    port = available_port()

    def request(method, path, body=None, headers=None):
        conn = HTTPConnection("127.0.0.1", port, timeout=5)
        try:
            conn.request(method, path, body=body, headers=headers or {})
            response = conn.getresponse()
            return response.status, response.read()
        finally:
            conn.close()

    def send(scenario, origin=APP_ORIGIN):
        status, _ = request(
            "POST", f"/session-fixture/confirm/{scenario}", b"{}",
            {"Origin": origin, "Content-Type": "application/json"},
        )
        return status

    def ready():
        if server.poll() is not None:
            raise RuntimeError("Mesh HTTP fixture stopped before verification")
        try:
            return request("GET", "/session-fixture/ready") == (200, b"bind-session-fixture")
        except OSError:
            return False

    with subprocess.Popen(
        [binary], env={**env, "BIND_SESSION_TEST_HTTP_PORT": str(port)}
    ) as server:
        try:
            wait_until(ready, "Mesh HTTP fixture")
            # Ordinary JSON requests from two synthetic browser origins.
            status = send("serial", "https://other.example")
            if status != 403:
                raise RuntimeError(f"cross-site POST returned {status}, expected 403")
            started = time.monotonic()
            statuses = [send("serial") for _ in range(11)]
            if statuses != [200] * 10 + [429] or time.monotonic() - started >= 60:
                raise RuntimeError(f"unexpected statuses for 11 attempts in one minute: {statuses}")
            print("PASS: cross-site POST returned 403 and the eleventh confirmation returned 429")

            # Bounded local concurrency to exercise the atomic database counter.
            with ThreadPoolExecutor(max_workers=16) as clients:
                statuses = sorted(clients.map(send, ["concurrent"] * 16))
            if statuses != [200] * 10 + [429] * 6:
                raise RuntimeError(f"unexpected statuses for 16 concurrent attempts: {statuses}")
            print("PASS: 16 concurrent confirmations admitted exactly ten")
        finally:
            server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()


def local_environment(work):
    # Ignore inherited PostgreSQL connection/credential settings. The only
    # cluster this driver connects to is the fresh loopback cluster below.
    env = {
        key: value for key, value in os.environ.items()
        if not key.startswith(("PG", "BIND_SESSION_TEST_"))
    }
    env["PGPASSFILE"] = str(work / "unused-pgpass")
    env["PGSERVICEFILE"] = str(work / "unused-pgservice")
    return env


def verify_postgres(binary, work):
    bindir = os.environ.get("PG_BINDIR") or subprocess.check_output(
        ["pg_config", "--bindir"], text=True, timeout=15
    ).strip()
    pg = Path(bindir)
    data = work / "postgres"
    port = available_port()
    env = local_environment(work)
    subprocess.run(
        [pg / "initdb", "-D", data, "-U", "bind_session_test", "-A", "trust",
         "--no-locale", "--encoding=UTF8"],
        check=True, stdout=subprocess.DEVNULL, env=env, timeout=60,
    )
    try:
        log = work / "postgres.log"
        started = subprocess.run(
            [pg / "pg_ctl", "-D", data, "-l", log, "-w", "-t", "15",
             "-o", f"-h 127.0.0.1 -p {port} -c unix_socket_directories='' -c statement_timeout=10000",
             "start"],
            stdout=subprocess.DEVNULL, env=env, timeout=25,
        )
        if started.returncode != 0:
            raise RuntimeError(log.read_text())
        database_url = f"postgresql://bind_session_test@127.0.0.1:{port}/postgres?sslmode=disable"
        psql = [pg / "psql", "-X", "-w", "-v", "ON_ERROR_STOP=1", database_url]
        subprocess.run([*psql, "-Atc", "SHOW server_version"], check=True, env=env, timeout=15)
        subprocess.run(
            [*psql, "-q", "-1", "-f", ACCOUNTS, "-f", ATTEMPTS.with_suffix(".up.sql")],
            check=True, env=env, timeout=30,
        )
        fixture_env = {**env, "BIND_SESSION_TEST_DB_PORT": str(port)}
        subprocess.run(
            [binary], env={**fixture_env, "BIND_SESSION_TEST_HTTP_PORT": "0"},
            check=True, timeout=60,
        )
        verify_http(binary, fixture_env)
        subprocess.run(
            [*psql, "-q", "-1", "-f", ATTEMPTS.with_suffix(".down.sql")],
            check=True, env=env, timeout=30,
        )
        dropped = subprocess.check_output(
            [*psql, "-Atc", "SELECT to_regclass('public.sign_in_attempts') IS NULL"],
            text=True, env=env, timeout=15,
        ).strip()
        if dropped != "t":
            raise RuntimeError("rate-limit down migration left the table behind")
        print("PASS: rate-limit down migration removed the table")
    finally:
        if (data / "postmaster.pid").exists():
            subprocess.run(
                [pg / "pg_ctl", "-D", data, "-m", "immediate", "-w", "-t", "10", "stop"],
                check=True, stdout=subprocess.DEVNULL, env=env, timeout=20,
            )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mesh-revision", default=MESH_REVISION,
                        help="exact recorded Mesh SHA (default: %(default)s)")
    parser.add_argument("--preflight", action="store_true",
                        help="check canonical migration files and compiler revision only")
    args = parser.parse_args()
    try:
        require_migrations()
        meshc = os.environ.get("MESHC", "meshc")
        require_compiler(meshc, args.mesh_revision)
        if args.preflight:
            print("PASS: migration files and native compiler revision available")
            return
        # No meshc test or meshc verify here: those are separate hermetic gates.
        with tempfile.TemporaryDirectory(prefix="bind-session-") as temp:
            work = Path(temp)
            fixture_binary = work / "session-fixture"
            subprocess.run(
                [meshc, "build", FIXTURE, "--output", fixture_binary],
                check=True, timeout=180,
            )
            verify_postgres(fixture_binary, work)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        parser.exit(1, f"session integration gate: {error}\n")


if __name__ == "__main__":
    main()
