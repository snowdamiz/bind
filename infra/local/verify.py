#!/usr/bin/env python3
"""Hosted T0.2.1 gate: disposable Compose project, real make targets and pinned Mesh stubs."""

import errno
import hashlib
import ipaddress
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parents[2]
COMPOSE = ["docker", "compose", "--project-directory", str(ROOT / "infra/local"),
           "-f", str(ROOT / "infra/local/compose.yml")]
SERVICES = ROOT / "scripts/dev-services"
SERVICE_PORTS = tuple(int(os.environ.get(name + "_PORT", default)) for name, default in (
    ("GATEWAY", "8081"), ("API", "8082"), ("LOADER", "8083"), ("WORKER", "8084"),
))


def run(args, timeout=30, **kwargs):
    return subprocess.run(args, cwd=ROOT, check=True, text=True, timeout=timeout, **kwargs)


def output(args, timeout=30):
    return run(args, timeout=timeout, stdout=subprocess.PIPE).stdout.strip()


def expect_occupied():
    # A TCP listener need not answer HTTP or impersonate a Bind service.
    port = SERVICE_PORTS[0]
    for family, address in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        try:
            with socket.socket(family) as occupied:
                occupied.bind((address, port))
                occupied.listen()
                result = subprocess.run([SERVICES, "start"], capture_output=True, text=True, timeout=5)
                assert result.returncode != 0 and f"port {port}" in result.stderr, result
        except OSError as error:
            if family == socket.AF_INET6 and error.errno in (
                errno.EAFNOSUPPORT, errno.EPROTONOSUPPORT, errno.EADDRNOTAVAIL
            ):
                print("IPv6 loopback unavailable; skipped IPv6 occupied-port check", flush=True)
                continue
            raise
        print(f"PASS occupied native service port {address}:{port} rejected before startup", flush=True)


def wait_for_health(dev):
    # Includes first-time service build, image pulls, readiness and migrations.
    deadline = time.monotonic() + 420
    while time.monotonic() < deadline:
        assert dev.poll() is None, f"make dev exited {dev.returncode}"
        result = subprocess.run([SERVICES, "check"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        if result.returncode == 0:
            assert dev.poll() is None, "make dev exited while checking readiness"
            return
        time.sleep(1)
    raise RuntimeError("make dev did not make all four direct health endpoints ready")


def pg_output(query):
    return output(COMPOSE + ["exec", "-T", "postgres", "sh", "-ec",
        'PGPASSWORD="$BIND_MIGRATOR_PASSWORD" psql -h 127.0.0.1 -U bind_migrator -d "$POSTGRES_DB" '
        '-X -w -qAt -v ON_ERROR_STOP=1 -F "$(printf \'\\t\')" -c "$1"', "sh", query])


def ch_output(query):
    return output(COMPOSE + ["exec", "-T", "clickhouse", "sh", "-ec",
        'clickhouse-client --host 127.0.0.1 --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" '
        '--database "$CLICKHOUSE_DB" --query "$1"', "sh", query])


def postgres_authority():
    roles = "'bind_migrator', 'bind_api', 'bind_gateway', 'bind_loader', 'bind_load_dispatcher', 'bind_worker', 'bind_worker_sandbox'"
    assert pg_output(f"""
        SELECT count(*) = 7 AND bool_and(rolcanlogin AND NOT rolsuper AND NOT rolcreatedb
            AND NOT rolcreaterole AND NOT rolreplication AND NOT rolbypassrls)
        FROM pg_roles WHERE rolname IN ({roles})
    """) == "t", "Missing or privileged Bind PostgreSQL roles"
    assert pg_output("""
        SELECT current_user = 'bind_migrator'
            AND pg_get_userbyid(datdba) = current_user
            AND (SELECT pg_get_userbyid(relowner) = current_user
                 FROM pg_class WHERE oid = 'public.bind_schema_migrations'::regclass)
            AND (SELECT pg_get_userbyid(proowner) = current_user
                 FROM pg_proc WHERE oid = 'public.loader_registry_snapshot(bigint,bigint,bigint)'::regprocedure)
            AND has_function_privilege('bind_loader', 'public.loader_registry_snapshot(bigint,bigint,bigint)', 'EXECUTE')
            AND has_table_privilege('bind_loader', 'public.registry_project_snapshots', 'SELECT')
            AND NOT pg_has_role('bind_loader', 'bind_migrator', 'MEMBER')
        FROM pg_database WHERE datname = current_database()
    """) == "t", "Canonical schema ownership or loader grants differ from the restricted role contract"
    print("PASS restricted PostgreSQL migrator owns schema; runtime roles and snapshot grants present", flush=True)


def canonical_history():
    pg_files = sorted((ROOT / "db/migrations/postgres").glob("*.up.sql"))
    ch_files = sorted((ROOT / "db/migrations/clickhouse").glob("*.sql"))
    expected_pg = "\n".join(
        f"{p.name}\t{hashlib.sha256(p.read_bytes()).hexdigest()}\t"
        f"{hashlib.sha256(p.with_name(p.name.replace('.up.sql', '.down.sql')).read_bytes()).hexdigest()}"
        for p in pg_files
    )
    expected_ch = "\n".join(
        f"{p.name}\t{hashlib.sha256(p.read_bytes()).hexdigest()}\t{phase}"
        for p in ch_files for phase in ("started", "applied")
    )
    pg_history = pg_output('SELECT filename, sha256, down_sha256 FROM public.bind_schema_migrations ORDER BY filename COLLATE "C"')
    ch_history = ch_output("SELECT filename, sha256, phase FROM bind_schema_migrations ORDER BY filename, phase FORMAT TSVRaw")
    assert pg_history == expected_pg, "PostgreSQL migration history differs from canonical files"
    assert ch_history == expected_ch, "ClickHouse migration history differs from canonical files"
    print(f"PASS real canonical migration histories: {len(pg_files)} PostgreSQL pairs, {len(ch_files)} ClickHouse files", flush=True)
    return (
        pg_output('SELECT * FROM public.bind_schema_migrations ORDER BY filename COLLATE "C"'),
        ch_output("SELECT * FROM bind_schema_migrations ORDER BY filename, phase FORMAT TSVRaw"),
    )


def compose_bindings():
    for service, target in (("postgres", 5432), ("clickhouse", 8123), ("clickhouse", 9000),
                            ("minio", 9000), ("minio", 9001)):
        published = output(COMPOSE + ["port", service, str(target)])
        assert published.startswith("127.0.0.1:") and published.count("\n") == 0, published
        print(f"{service}:{target} published at {published}", flush=True)


def native_bindings():
    # The direct HTTP health check does not prove the server bound only
    # loopback. Inspect the actual sockets on the hosted Linux runner.
    listeners = {str(port): [] for port in SERVICE_PORTS}
    for line in output(["ss", "-H", "-ltn"]).splitlines():
        host, port = line.split()[3].rsplit(":", 1)
        if port in listeners:
            listeners[port].append(host.strip("[]"))
    print(f"Actual native health listener addresses: {listeners}", flush=True)

    def loopback(host):
        try:
            address = ipaddress.ip_address(host)
            return address.is_loopback or (
                isinstance(address, ipaddress.IPv6Address)
                and address.ipv4_mapped is not None
                and address.ipv4_mapped.is_loopback
            )
        except ValueError:
            return False

    return all(hosts and all(loopback(host) for host in hosts) for hosts in listeners.values())


def stop(dev, supervisor_only=False):
    if dev.poll() is None:
        if supervisor_only:
            dev.terminate()
        else:
            # make and its foreground supervisor receive SIGTERM; the latter
            # forwards it to the four detached service processes and reaps them.
            os.killpg(dev.pid, signal.SIGTERM)
        try:
            dev.wait(timeout=20)
        except subprocess.TimeoutExpired:
            os.killpg(dev.pid, signal.SIGKILL)
            dev.wait(timeout=5)
            raise RuntimeError("Development launcher did not exit after SIGTERM")
    # make may exit before the supervisor finishes. Require all actual ports
    # to become available again before returning or starting another launcher.
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        result = subprocess.run([SERVICES, "preflight"], capture_output=True, text=True, timeout=5)
        if result.returncode == 0:
            print("PASS all direct service ports released", flush=True)
            return
        time.sleep(0.25)
    raise RuntimeError("Native service ports remained occupied after shutdown")


def service_child(supervisor, name):
    # Linux fixture only: identify an exact executable among the supervisor's
    # own children before signaling it. Never signal an arbitrary port owner.
    children = Path(f"/proc/{supervisor.pid}/task/{supervisor.pid}/children").read_text().split()
    binary = (ROOT / ".build/bin" / name).resolve()
    matches = [int(pid) for pid in children if Path(f"/proc/{pid}/exe").resolve() == binary]
    assert len(matches) == 1, f"Expected exactly one {name} child: {matches}"
    return matches[0]


def main():
    # This gate owns its project's containers and volumes. Never run it using
    # a developer's normal project or staging/production project.
    project = os.environ.get("COMPOSE_PROJECT_NAME", "")
    assert project.startswith("bind-local-ci-") and len(project) > len("bind-local-ci-")
    assert not output(COMPOSE + ["ps", "-aq"]), "Fixture project already has containers"
    assert not output(["docker", "volume", "ls", "-q", "--filter", f"label=com.docker.compose.project={project}"]), (
        "Fixture project already has volumes"
    )
    run(COMPOSE + ["config", "--quiet"])
    expect_occupied()
    run([SERVICES, "preflight"])
    log_path = Path(os.environ["RUNNER_TEMP"]) / "bind-local-dev.log"
    with log_path.open("w") as log:
        dev = subprocess.Popen(["make", "dev"], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT,
                               start_new_session=True)
        try:
            wait_for_health(dev)
            compose_bindings()
            postgres_authority()
            history = canonical_history()
            # A second invocation of the real canonical runner must be a no-op.
            config = output(COMPOSE + ["config", "--format", "json"])
            run([ROOT / "infra/local/migrate"], timeout=60, input=config)
            assert canonical_history() == history, "Migration replay changed history rows"
            print("PASS full migration histories unchanged on replay", flush=True)
            run(["make", "smoke"], timeout=90)
            run(["make", "smoke"], timeout=90)
            loopback_only = native_bindings()
            assert dev.poll() is None, "make dev exited before smoke completed"
            # Try to launch another supervisor while the real services occupy
            # their ports; it must not start a second set of processes.
            collision = subprocess.run([SERVICES, "start"], capture_output=True, text=True, timeout=5)
            assert collision.returncode != 0 and f"port {SERVICE_PORTS[0]}" in collision.stderr, collision
            run([SERVICES, "check"])
        finally:
            stop(dev)
    # Also exercise the supervisor directly to check its successful graceful
    # exit status, independently of make's own signal handling.
    with log_path.open("a") as log:
        supervisor = subprocess.Popen([SERVICES], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT,
                                       start_new_session=True)
        try:
            wait_for_health(supervisor)
        finally:
            stop(supervisor, supervisor_only=True)
        assert supervisor.returncode == 0, f"Supervisor exit status {supervisor.returncode}"
        for failure in ("child-exit", "stuck-child"):
            supervisor = subprocess.Popen([SERVICES], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT,
                                          start_new_session=True)
            try:
                wait_for_health(supervisor)
                pid = service_child(supervisor, "loader")
                if failure == "child-exit":
                    os.kill(pid, signal.SIGTERM)
                else:
                    # A stopped service cannot handle SIGTERM. The supervisor
                    # must kill and reap it after the shared shutdown deadline.
                    os.kill(pid, signal.SIGSTOP)
                    supervisor.terminate()
                assert supervisor.wait(timeout=20) == 1, f"Supervisor did not report {failure}"
            finally:
                stop(supervisor, supervisor_only=True)
            print(f"PASS real service lifecycle: {failure}", flush=True)
    compose_log = Path(os.environ["RUNNER_TEMP"]) / "bind-local-compose.log"
    with compose_log.open("w") as log:
        run(COMPOSE + ["logs", "--no-color", "--tail", "200"], stdout=log, stderr=subprocess.STDOUT)
    run(["make", "dev-down"], timeout=60)
    assert not output(COMPOSE + ["ps", "-aq"]), "make dev-down did not remove all containers"
    assert loopback_only, "Mesh native health listeners are not loopback-only; qualify/fix the pinned bind-address behavior"
    print("PASS T0.2.1: real make dev, canonical schema, direct health, MinIO fixture write/read/delete, bounded shutdown", flush=True)


if __name__ == "__main__":
    try:
        main()
    finally:
        log = Path(os.environ.get("RUNNER_TEMP", "/nonexistent")) / "bind-local-dev.log"
        if log.is_file():
            print(log.read_text(errors="replace"), file=sys.stderr)
