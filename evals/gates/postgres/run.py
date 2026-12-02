#!/usr/bin/env python3
import argparse
import hashlib
import json
import math
import os
import platform
import re
import secrets
import shlex
import signal
import socket
import subprocess
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import quote


TRANSACTIONS = 200
# The Mesh coordinator holds the ready barrier for at most 30 seconds.
OPEN_OBSERVATION_TIMEOUT_S = 5.0
OPEN_OBSERVATION_INTERVAL_S = 0.05
MESH_REVISION = "f8050490b4c5729505fa6028deaa2dd2607fb789"
POSTGRES_VERSION_NUM = 180007
HISTORICAL_SOURCE = "865650238bf84c3f2a3121736ce8f568a7a74314"
GATE = Path(__file__).resolve().parent
ARTIFACT_FILES = {
    "bin/meshc", "lib/libmesh_rt.a", "lib/libmesh_test_rt.a",
    "mesh-pin.txt", "meshc-version.txt", "build-toolchain.txt",
}
OBSERVATION_SQL = """
SELECT count(*) AS backends,
    count(*) FILTER (WHERE a.state = 'idle in transaction') AS transactions,
    count(*) FILTER (WHERE s.ssl) AS tls,
    count(DISTINCT a.backend_xid::text) AS write_xids,
    (SELECT count(*) FROM gate_writes) AS visible_rows
FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid)
WHERE a.datname = current_database() AND a.usename = 'bind_gate'
  AND a.pid <> pg_backend_pid();
"""
OPEN_FIELDS = ("backends", "transactions", "tls", "write_xids", "visible_rows")


def command(*args, timeout=30, env=None, input_text=None):
    return subprocess.run(
        args, timeout=timeout, env=env, input=input_text, capture_output=True, text=True
    )


def checked(*args, **kwargs):
    result = command(*args, **kwargs)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited {result.returncode}\n{result.stdout}{result.stderr}")
    return result.stdout.strip()


def clean_env():
    return {key: value for key, value in os.environ.items()
            if not key.startswith(("PG", "MESH_", "BIND_POSTGRES_GATE_"))}


def sha256(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def verify_artifact(artifact, revision):
    """Use the exact extracted Mesh CI artifact, never a PATH compiler/runtime."""
    artifact = artifact.resolve(strict=True)
    manifest = artifact / "SHA256SUMS"
    hashes = {}
    for line in manifest.read_text().splitlines():
        match = re.fullmatch(r"([0-9a-f]{64}) [ *](.+)", line)
        if not match or match[2] not in ARTIFACT_FILES or match[2] in hashes:
            raise RuntimeError(f"unexpected toolchain manifest entry: {line!r}")
        hashes[match[2]] = match[1]
    if hashes.keys() != ARTIFACT_FILES:
        raise RuntimeError("incomplete Mesh toolchain checksum manifest")
    for name, digest in hashes.items():
        if sha256(artifact / name) != digest:
            raise RuntimeError(f"Mesh artifact checksum mismatch: {name}")
    if (artifact / "mesh-pin.txt").read_text().strip() != revision:
        raise RuntimeError(f"Mesh artifact does not record requested revision {revision}")
    meshc = artifact / "bin/meshc"
    version = checked(meshc, "--version", env=clean_env())
    if (version != (artifact / "meshc-version.txt").read_text().strip()
            or f"(git {revision})" not in version):
        raise RuntimeError(f"Mesh compiler does not identify requested revision {revision}: {version}")
    return {
        "path": str(artifact),
        "revision": revision,
        "meshc_version": version,
        "build_toolchain": (artifact / "build-toolchain.txt").read_text().strip(),
        "sha256sums": hashes,
        "manifest_sha256": sha256(manifest),
    }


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
    (server / "server.key").chmod(0o600)
    return server


def pg(pg_bin, *args, **kwargs):
    return checked(pg_bin / args[0], *args[1:], env=clean_env(), **kwargs)


def psql(pg_bin, work, port, db, sql, *, timeout=30):
    return pg(
        pg_bin, "psql", "-XAtw", "--set", "ON_ERROR_STOP=1",
        "--host", work / "socket", "--port", str(port), "--username", "bind_gate_admin",
        "--dbname", db, input_text=sql, timeout=timeout,
    )


@contextmanager
def postgres_cluster(pg_bin, work, server, *, expected_version=POSTGRES_VERSION_NUM):
    """Fresh unprivileged native cluster; only the private admin socket trusts local callers."""
    data = work / "postgres"
    sockets = work / "socket"
    sockets.mkdir(mode=0o700)
    # Reserve an ephemeral loopback port. A lost bind race is a startup failure,
    # not a reason to connect to a pre-existing PostgreSQL instance.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    pg(
        pg_bin, "initdb", "-D", data, "--username=bind_gate_admin",
        "--auth-local=trust", "--auth-host=scram-sha-256",
        "--no-locale", "--encoding=UTF8", timeout=90,
    )
    (data / "pg_hba.conf").write_text(
        "local   all        bind_gate_admin             trust\n"
        "local   all        all                         reject\n"
        "hostssl bind_gate  bind_gate       127.0.0.1/32 scram-sha-256\n"
        "hostnossl all      all             127.0.0.1/32 reject\n"
    )
    options = shlex.join([
        "-h", "127.0.0.1", "-p", str(port), "-k", str(sockets),
        "-c", "unix_socket_permissions=0700",
        "-c", "ssl=on", "-c", f"ssl_cert_file={server / 'server.crt'}",
        "-c", f"ssl_key_file={server / 'server.key'}",
        "-c", "max_connections=210", "-c", "shared_buffers=64MB",
        "-c", "password_encryption=scram-sha-256",
        "-c", "fsync=on", "-c", "synchronous_commit=on",
    ])
    try:
        pg(pg_bin, "pg_ctl", "-D", data, "-l", work / "postgres.log",
           "-o", options, "-w", "-t", "45", "start", timeout=60)
        version = int(psql(pg_bin, work, port, "postgres", "SHOW server_version_num;"))
        if version != expected_version:
            raise RuntimeError(f"expected server_version_num={expected_version}, got {version}")
        yield port
    finally:
        if (data / "postmaster.pid").exists():
            pg(pg_bin, "pg_ctl", "-D", data, "-m", "fast", "-w", "-t", "30", "stop", timeout=45)


def setup_database(pg_bin, work, port, password):
    psql(pg_bin, work, port, "postgres", f"""
        CREATE ROLE bind_gate LOGIN PASSWORD '{password}';
        CREATE DATABASE bind_gate OWNER bind_gate;
    """)
    psql(pg_bin, work, port, "bind_gate", """
        SET ROLE bind_gate;
        CREATE TABLE gate_writes (id integer PRIMARY KEY);
    """)
    settings = psql(pg_bin, work, port, "postgres", """
        SELECT current_setting('ssl'), current_setting('password_encryption'),
               current_setting('max_connections'), current_setting('fsync'),
               current_setting('synchronous_commit'),
               (SELECT rolpassword LIKE 'SCRAM-SHA-256$%' FROM pg_authid WHERE rolname = 'bind_gate');
    """)
    if settings != "on|scram-sha-256|210|on|on|t":
        raise RuntimeError(f"unexpected PostgreSQL settings: {settings!r}")
    return dict(ssl=True, password_encryption="scram-sha-256", max_connections=210,
                fsync=True, synchronous_commit=True, scram_verifier=True)


def mesh_env(url, *, probe=False, markers=None):
    env = dict(clean_env(), BIND_POSTGRES_GATE_URL=url, BIND_POSTGRES_GATE_PROBE=str(int(probe)))
    if markers is not None:
        env["BIND_POSTGRES_GATE_MARKERS"] = str(markers)
    return env


def url_for(host, port, password, ca=None):
    base = f"postgres://bind_gate:{password}@{host}:{port}/bind_gate"
    if ca is None:
        return f"{base}?sslmode=disable"
    return f"{base}?sslmode=verify-full&sslrootcert={quote(str(ca), safe='')}"


def verify_tls_controls(binary, work, port, password, receipts):
    ca = work / "gate-ca.crt"
    controls = (
        ("untrusted CA", url_for("127.0.0.1", port, password, work / "unrelated-ca.crt"),
         ("UnknownIssuer", "unknown issuer")),
        ("wrong server name", url_for("localhost", port, password, ca),
         ('certificate not valid for name "localhost"', "NotValidForName")),
        ("wrong SCRAM password", url_for("127.0.0.1", port, secrets.token_hex(24), ca),
         ("password authentication failed",)),
        ("plaintext", url_for("127.0.0.1", port, password), ("pg_hba.conf rejects connection",)),
    )
    # A working positive probe prevents a broken pool/runtime from passing the four
    # controls merely by refusing every connection.
    positive_url = url_for("127.0.0.1", port, password, ca)
    result = command(binary, env=mesh_env(positive_url, probe=True), timeout=30)
    if result.returncode or result.stdout or result.stderr:
        detail = (result.stdout + result.stderr).replace(positive_url, "[redacted URL]")
        raise RuntimeError(f"valid TLS pool probe failed (exit {result.returncode})\n{detail}")
    receipts["valid TLS"] = {"exit_code": 0}
    for label, url, expected in controls:
        result = command(binary, env=mesh_env(url, probe=True), timeout=30)
        if (
            result.returncode != 1
            or not result.stdout.startswith("FAIL pool probe: ")
            or not any(reason in result.stdout for reason in expected)
        ):
            detail = (result.stdout + result.stderr).replace(url, "[redacted URL]")
            # The wrong-password control uses a separate random secret.
            detail = re.sub(r"\b[0-9a-f]{48}\b", "[redacted]", detail)
            raise RuntimeError(f"{label} control did not fail as expected (exit {result.returncode})\n{detail}")
        matched = next(reason for reason in expected if reason in result.stdout)
        receipts[label] = {"exit_code": result.returncode, "matched_reason": matched}
        print(f"PASS rejected {label}", flush=True)


def observe_open(pg_bin, work, port, *, timeout=30):
    # A new native session on every call gives a fresh activity snapshot.
    raw = psql(pg_bin, work, port, "bind_gate", OBSERVATION_SQL, timeout=timeout)
    values = raw.split("|")
    if len(values) != len(OPEN_FIELDS) or not all(value.isdecimal() for value in values):
        raise RuntimeError(f"unexpected PostgreSQL observation: {raw!r}")
    return dict(zip(OPEN_FIELDS, map(int, values)))


def verify_open(observed):
    expected = dict(backends=TRANSACTIONS, transactions=TRANSACTIONS, tls=TRANSACTIONS,
                    write_xids=TRANSACTIONS, visible_rows=0)
    if observed != expected:
        raise RuntimeError(f"expected PostgreSQL observation {expected}, got {observed}")


def observation_time_left(child, deadline):
    if child.poll() is not None:
        raise RuntimeError(f"Mesh exited {child.returncode} while awaiting PostgreSQL observation")
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise RuntimeError("timed out waiting for a complete PostgreSQL observation")
    return remaining


def await_open(child, pg_bin, work, port, receipt, deadline):
    # Activity and XIDs are sampled backend by backend. Do not combine
    # observations, or assume the ready marker alone proves simultaneous writes.
    evidence = receipt["before_commit_observation"] = dict(
        attempts=0, first=None, last=None,
        timeout_s=OPEN_OBSERVATION_TIMEOUT_S,
    )
    while True:
        remaining = observation_time_left(child, deadline)
        evidence["attempts"] += 1
        observed = observe_open(pg_bin, work, port, timeout=remaining)
        if evidence["first"] is None:
            evidence["first"] = observed
        evidence["last"] = receipt["before_commit"] = observed

        try:
            verify_open(observed)
        except RuntimeError:
            # Only retry an incomplete transaction/XID census. Any visible
            # write, unexpected backend or TLS count, or excess is fatal.
            if (observed["visible_rows"] != 0
                    or observed["backends"] != TRANSACTIONS
                    or observed["tls"] != TRANSACTIONS
                    or observed["transactions"] > TRANSACTIONS
                    or observed["write_xids"] > TRANSACTIONS):
                raise
        else:
            observation_time_left(child, deadline)
            return observed

        remaining = observation_time_left(child, deadline)
        time.sleep(min(OPEN_OBSERVATION_INTERVAL_S, remaining))


def verify_receipts(output):
    timings = {}
    for line in output.splitlines():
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
    return timings


def latency(samples):
    ordered = sorted(samples)
    percentiles = {}
    for percentile in (50, 95, 99):
        rank = math.ceil(percentile * len(ordered) / 100)
        percentiles[f"p{percentile}"] = ordered[rank - 1] / 1_000_000
    return dict(percentiles, max=ordered[-1] / 1_000_000)


def observe_persisted(pg_bin, work, port):
    raw = psql(pg_bin, work, port, "bind_gate", f"""
        SELECT count(*), coalesce(array_agg(id ORDER BY id) =
            ARRAY(SELECT generate_series(1, {TRANSACTIONS})), false)
        FROM gate_writes;
    """)
    count, exact_ids = raw.split("|")
    return dict(count=int(count), exact_ids=exact_ids == "t")


def run_transactions(binary, pg_bin, work, port, password, receipt):
    markers = work / "markers"
    markers.mkdir()
    stdout, stderr = work / "mesh.stdout", work / "mesh.stderr"
    url = url_for("127.0.0.1", port, password, work / "gate-ca.crt")
    with stdout.open("w") as output, stderr.open("w") as errors:
        # The fresh marker cannot predate child launch or the last absent check.
        ready_not_before = time.monotonic()
        child = subprocess.Popen(
            [binary], env=mesh_env(url, markers=markers), stdout=output, stderr=errors,
        )
        try:
            deadline = time.monotonic() + 90
            while True:
                checked_at = time.monotonic()
                if (markers / "ready").exists():
                    break
                ready_not_before = checked_at
                if child.poll() is not None:
                    raise RuntimeError(f"Mesh exited {child.returncode} before observation\n{stdout.read_text()}{stderr.read_text()}")
                if time.monotonic() >= deadline:
                    raise RuntimeError("timed out waiting for all 200 open transactions")
                time.sleep(0.05)
            if (markers / "ready").read_text() != str(TRANSACTIONS):
                raise RuntimeError("unexpected Mesh ready marker")
            # A separate native PostgreSQL connection—not a client counting its
            # own receipts—observes the held transactions before any release.
            # Charge delayed marker detection, too: the host deadline must
            # precede the coordinator's unchanged 30-second barrier deadline.
            observation_deadline = ready_not_before + OPEN_OBSERVATION_TIMEOUT_S
            observed = await_open(child, pg_bin, work, port, receipt, observation_deadline)
            print("OPEN " + " ".join(f"{key}={value}" for key, value in observed.items()), flush=True)
            observation_time_left(child, observation_deadline)
            (markers / "release").touch()
            child.wait(timeout=90)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
    if child.returncode or stderr.read_text():
        raise RuntimeError(f"Mesh exited {child.returncode}\n{stdout.read_text()}{stderr.read_text()}")
    finished = markers / "finished"
    if not finished.is_file() or finished.read_text() != str(TRANSACTIONS):
        raise RuntimeError("missing or invalid Mesh completion marker")
    receipt["coordinator_completed"] = True
    timings = verify_receipts(stdout.read_text())
    receipt["commit_receipts"] = [
        dict(id=worker, elapsed_ns=times[0], excluding_barrier_ns=times[1])
        for worker, times in sorted(timings.items())
    ]
    persisted = observe_persisted(pg_bin, work, port)
    receipt["after_commit"] = persisted
    if persisted != dict(count=TRANSACTIONS, exact_ids=True):
        raise RuntimeError(f"expected exactly rows 1 through {TRANSACTIONS}, got {persisted}")

    elapsed, excluding_barrier = zip(*timings.values())
    receipt["latency_ms"] = {
        "including_barrier": latency(elapsed), "excluding_barrier": latency(excluding_barrier),
    }
    for label, samples in receipt["latency_ms"].items():
        print(f"Transaction latency {label}: " + " ".join(
            f"{key}={value:.3f}ms" for key, value in samples.items()
        ), flush=True)


def run_gate(artifact, revision, pg_bin, work, receipt):
    pg_bin = pg_bin.resolve(strict=True)
    receipt["mesh_artifact"] = verify_artifact(artifact, revision)
    artifact = Path(receipt["mesh_artifact"]["path"])
    receipt["postgres_bin"] = str(pg_bin)
    receipt["postgres_executable_version"] = pg(pg_bin, "postgres", "--version")
    if not re.match(r"^postgres \(PostgreSQL\) 18\.7(?:\s|$)", receipt["postgres_executable_version"]):
        raise RuntimeError("qualification requires native PostgreSQL 18.7 binaries")
    print(receipt["mesh_artifact"]["meshc_version"], flush=True)
    binary = work / "postgres-gate"
    checked(artifact / "bin/meshc", "build", GATE, "--opt-level", "2", "--output", binary,
            env=dict(clean_env(), MESH_RT_LIB_PATH=str(artifact / "lib/libmesh_rt.a")), timeout=180)
    receipt["gate_binary_sha256"] = sha256(binary)
    server = make_certificates(work)
    with postgres_cluster(pg_bin, work, server) as port:
        receipt["postgres_server_version"] = psql(pg_bin, work, port, "postgres", "SHOW server_version;")
        receipt["postgres_server_version_num"] = int(
            psql(pg_bin, work, port, "postgres", "SHOW server_version_num;")
        )
        print(receipt["postgres_server_version"], flush=True)
        password = secrets.token_hex(24)
        try:
            receipt["postgres_settings"] = setup_database(pg_bin, work, port, password)
            receipt["tls_controls"] = {}
            verify_tls_controls(binary, work, port, password, receipt["tls_controls"])
            run_transactions(binary, pg_bin, work, port, password, receipt)
        except RuntimeError as error:
            # Mesh diagnostics can contain a connection URL. Never retain its password.
            raise RuntimeError(str(error).replace(password, "[redacted]")) from None
    receipt.update(attempted=TRANSACTIONS, committed=TRANSACTIONS, persisted=TRANSACTIONS, errors=0)


def interrupt(_signum, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description="Run the isolated native Bind PostgreSQL 18.7 gate.")
    parser.add_argument("--mesh-artifact", required=True, type=Path,
                        help="extracted, checksummed Mesh CI artifact directory")
    parser.add_argument("--mesh-revision", default=MESH_REVISION,
                        help="exact 40-character source SHA expected in Mesh artifact")
    parser.add_argument("--pg-bin", required=True, type=Path, help="native PostgreSQL 18.7 bin directory")
    parser.add_argument("--receipt", required=True, type=Path, help="new JSON output receipt path")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.mesh_revision):
        parser.error("--mesh-revision must be the exact lowercase 40-character source SHA")

    os.umask(0o077)
    signal.signal(signal.SIGTERM, interrupt)
    receipt = dict(status="FAIL", historical_source=HISTORICAL_SOURCE,
                   mesh_revision=args.mesh_revision, requested_transactions=TRANSACTIONS,
                   requested_mesh_artifact=str(args.mesh_artifact.resolve()),
                   requested_postgres_bin=str(args.pg_bin.resolve()),
                   platform=platform.platform(), machine=platform.machine(),
                   source_sha256={name: sha256(GATE / name) for name in ("main.mpl", "run.py")})
    started = time.monotonic()
    try:
        args.receipt.parent.mkdir(parents=True, exist_ok=True)
        with args.receipt.open("x") as result:
            try:
                with tempfile.TemporaryDirectory(prefix="bind-pg-gate-") as work:
                    run_gate(args.mesh_artifact, args.mesh_revision, args.pg_bin, Path(work), receipt)
                receipt["status"] = "PASS"
            except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired, KeyboardInterrupt) as error:
                receipt["error"] = str(error or "interrupted")
            finally:
                receipt["duration_s"] = time.monotonic() - started
                json.dump(receipt, result, indent=2, sort_keys=True)
                result.write("\n")
    except OSError as error:
        parser.exit(1, f"FAIL receipt: {error}\n")

    print(f"Receipt: {args.receipt.resolve()}", flush=True)
    if receipt["status"] != "PASS":
        parser.exit(1, f"FAIL {receipt['error']}\n")
    print(f"PASS attempted={TRANSACTIONS} committed={TRANSACTIONS} persisted={TRANSACTIONS} errors=0")


if __name__ == "__main__":
    main()
