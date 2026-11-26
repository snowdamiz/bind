#!/usr/bin/env python3
"""Verify bind-session with Mesh HTTP and a disposable PostgreSQL database."""

from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time


FIXTURE = Path(__file__).resolve().parent
MIGRATIONS = FIXTURE.parents[2] / "db" / "migrations" / "postgres"
ACCOUNTS = MIGRATIONS / "20261126193942_accounts.up.sql"
ATTEMPTS = MIGRATIONS / "20261126200440_sign_in_attempts"
APP_ORIGIN = "https://app.bind.test"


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
            response.read()
            return response.status
        finally:
            conn.close()

    def send(address, origin=APP_ORIGIN):
        return request(
            "POST", f"/confirm/{address}", b"{}",
            {"Origin": origin, "Content-Type": "application/json"},
        )

    def ready():
        if server.poll() is not None:
            raise RuntimeError("Mesh HTTP fixture stopped before verification")
        try:
            return request("GET", "/") == 404
        except OSError:
            return False

    with subprocess.Popen(
        [binary], env={**env, "BIND_SESSION_TEST_HTTP_PORT": str(port)}
    ) as server:
        try:
            wait_until(ready, "Mesh HTTP fixture")
            address = "198.51.100.2"
            status = send(address, "https://other.example")
            if status != 403:
                raise RuntimeError(f"cross-site POST returned {status}, expected 403")
            started = time.monotonic()
            statuses = [send(address) for _ in range(11)]
            if statuses != [200] * 10 + [429] or time.monotonic() - started >= 60:
                raise RuntimeError(f"unexpected statuses for 11 attempts in one minute: {statuses}")
            print("PASS: cross-site POST returned 403 and the eleventh confirmation returned 429")

            with ThreadPoolExecutor(max_workers=16) as clients:
                statuses = sorted(clients.map(send, ["198.51.100.3"] * 16))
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


def verify_postgres(binary, work):
    bindir = os.environ.get("PG_BINDIR") or subprocess.check_output(
        ["pg_config", "--bindir"], text=True
    ).strip()
    pg = Path(bindir)
    data = work / "postgres"
    port = available_port()
    subprocess.run(
        [pg / "initdb", "-D", data, "-U", "bind_session_test", "-A", "trust",
         "--no-locale", "--encoding=UTF8"],
        check=True, stdout=subprocess.DEVNULL,
    )
    try:
        log = work / "postgres.log"
        started = subprocess.run(
            [pg / "pg_ctl", "-D", data, "-l", log, "-w", "-t", "15",
             "-o", f"-h 127.0.0.1 -p {port} -c unix_socket_directories='' -c statement_timeout=10000",
             "start"],
            stdout=subprocess.DEVNULL,
        )
        if started.returncode != 0:
            raise RuntimeError(log.read_text())
        database_url = f"postgresql://bind_session_test@127.0.0.1:{port}/postgres?sslmode=disable"
        psql = [pg / "psql", "-X", "-w", "-v", "ON_ERROR_STOP=1", database_url]
        subprocess.run([*psql, "-Atc", "SHOW server_version"], check=True)
        subprocess.run(
            [*psql, "-q", "-1", "-f", ACCOUNTS, "-f", ATTEMPTS.with_suffix(".up.sql")],
            check=True,
        )
        env = {**os.environ, "BIND_SESSION_TEST_DATABASE_URL": database_url}
        subprocess.run([binary], env={**env, "BIND_SESSION_TEST_HTTP_PORT": "0"}, check=True)
        verify_http(binary, env)
        subprocess.run([*psql, "-q", "-1", "-f", ATTEMPTS.with_suffix(".down.sql")], check=True)
        dropped = subprocess.check_output(
            [*psql, "-Atc", "SELECT to_regclass('public.sign_in_attempts') IS NULL"],
            text=True,
        ).strip()
        if dropped != "t":
            raise RuntimeError("rate-limit down migration left the table behind")
        print("PASS: rate-limit down migration removed the table")
    finally:
        if (data / "postmaster.pid").exists():
            subprocess.run(
                [pg / "pg_ctl", "-D", data, "-m", "immediate", "-w", "-t", "10", "stop"],
                check=True, stdout=subprocess.DEVNULL,
            )


if __name__ == "__main__":
    meshc = os.environ.get("MESHC", "meshc")
    subprocess.run([meshc, "test", FIXTURE.parent], check=True)
    with tempfile.TemporaryDirectory(prefix="bind-session-") as temp:
        work = Path(temp)
        fixture_binary = work / "session-fixture"
        subprocess.run([meshc, "build", FIXTURE, "--output", fixture_binary], check=True)
        verify_postgres(fixture_binary, work)
