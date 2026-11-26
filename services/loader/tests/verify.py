#!/usr/bin/env python3
"""Run the loader service and deterministic fence races on disposable PG and MinIO."""
from contextlib import closing, contextmanager
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import runpy
import secrets
import socket
import subprocess
import sys
import tempfile
from threading import Thread
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
METADATA = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))
FENCE = ROOT / "evals/gates/stream-fence"
sys.path.insert(0, str(FENCE))
STORE = runpy.run_path(str(FENCE / "run.py"))
sys.path.pop(0)
TOKEN = secrets.token_hex(32)
CHECK_WAIT_SECONDS = 20


def wait_for(check):
    deadline = time.monotonic() + CHECK_WAIT_SECONDS
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError(f"condition did not hold within {CHECK_WAIT_SECONDS} seconds")


def http(host, method, path, body=None, headers=None):
    with closing(HTTPConnection(host, timeout=5)) as client:
        client.request(method, path, body=body, headers=headers or {})
        response = client.getresponse()
        return response.status, response.read()


@contextmanager
def loader_server(binary, directory, env):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    host = f"127.0.0.1:{port}"
    with open(Path(directory) / f"loader-{port}.log", "w+") as log:
        process = subprocess.Popen([binary], stderr=log, stdout=log,
                                   env={**env, "HTTP_PORT": str(port)})
        try:
            def ready():
                if process.poll() is not None:
                    raise RuntimeError(f"loader exited with status {process.returncode}")
                try:
                    return http(host, "GET", "/healthz") == (200, b'{"status":"ok","name":"loader"}')
                except OSError:
                    return False

            wait_for(ready)
            yield host
            assert process.poll() is None
        except BaseException:
            log.seek(0)
            print(log.read(), file=sys.stderr)
            raise
        finally:
            if process.poll() is None:
                process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=4)
                raise


@contextmanager
def before_list_response(target, action):
    """Run action after MinIO supplied the first LIST response and before the loader sees it."""
    actions = []
    failures = []

    class Proxy(BaseHTTPRequestHandler):
        def copy_request(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            try:
                with closing(HTTPConnection(target, timeout=5)) as client:
                    client.request(self.command, self.path, body=body, headers=dict(self.headers))
                    response = client.getresponse()
                    payload = response.read()
                    if self.command == "GET" and "list-type=2" in self.path and not actions:
                        actions.append(self.path)
                        action()
                    self.send_response(response.status)
                    for name, value in response.getheaders():
                        if name.lower() not in {"connection", "transfer-encoding", "content-length"}:
                            self.send_header(name, value)
                    length = response.getheader("Content-Length") if self.command == "HEAD" else len(payload)
                    self.send_header("Content-Length", str(length))
                    self.end_headers()
                    if self.command != "HEAD":
                        self.wfile.write(payload)
            except Exception as error:
                failures.append(error)
                self.send_error(502)

        do_GET = do_HEAD = do_PUT = copy_request

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Proxy) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            thread.join(timeout=5)
            assert len(actions) == 1, actions
            if failures:
                raise failures[0]


class Check:
    def __init__(self, db, directory, binary, driver, store):
        self.db = db
        self.directory = directory
        self.binary = binary
        self.driver = driver
        self.host, access_key, secret, _ = store
        self.env = {**os.environ,
                    "MESH_SCHEDULER_MAX_WORKERS": "4",
                    "BIND_SHARD_ID": "7",
                    "BIND_LOADER_DATABASE_URL": db.url("bind_loader", "bind_test"),
                    "BIND_STREAM_REGISTER_DATABASE_URL": db.url("bind_gateway", "bind_test"),
                    "BIND_STREAM_REGISTER_TOKEN": TOKEN,
                    "BIND_OBJECT_STORE_HOST": self.host,
                    "BIND_OBJECT_STORE_BUCKET": STORE["BUCKET"],
                    "BIND_OBJECT_STORE_REGION": "us-east-1",
                    "BIND_OBJECT_STORE_ACCESS_KEY": access_key,
                    "BIND_OBJECT_STORE_SECRET_KEY": secret,
                    "BIND_OBJECT_STORE_TLS": "false"}

    def command(self, *args, host=None, expect=None, error=None):
        env = {**self.env, "BIND_OBJECT_STORE_HOST": host or self.host}
        proc = subprocess.run([self.driver, *map(str, args)], env=env, text=True,
                              capture_output=True, timeout=30)
        if error is not None:
            assert proc.returncode != 0 and error in proc.stderr, proc
        else:
            assert proc.returncode == 0 and proc.stdout.strip() == expect, proc

    def register(self, shard, gateway, boot):
        return int(self.db.query(f"SELECT loader_register_stream({shard}, '{gateway}', '{boot}')",
                                 role="bind_gateway"))

    def lease(self, shard, holder):
        return int(self.db.query(f"SELECT loader_acquire_lease({shard}, '{holder}', 120000)",
                                 role="bind_loader"))

    def cursor(self, shard, gateway):
        return self.db.query("SELECT claimed_through || '|' || loaded_through || '|' || "
                             f"coalesce(retirement_kind, '') FROM loader_streams "
                             f"WHERE shard_id = {shard} AND gateway_id = '{gateway}'")

    def claims(self, shard, gateway):
        return [int(value) for value in self.db.query(
            f"SELECT ordinal FROM loader_segments WHERE shard_id = {shard} "
            f"AND gateway_id = '{gateway}' ORDER BY segment_no").splitlines()]

    def watermark(self, shard):
        return int(self.db.query(f"SELECT watermark_ns FROM loader_shards WHERE shard_id = {shard}"))

    def service(self):
        disabled = {**self.env, "BIND_LOADER_DATABASE_URL": "",
                    "BIND_STREAM_REGISTER_DATABASE_URL": "", "BIND_STREAM_REGISTER_TOKEN": ""}
        path = "/internal/streams/register"
        headers = {"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"}
        with loader_server(self.binary, self.directory, disabled) as host:
            assert http(host, "POST", path, b"{}", headers)[0] == 404
            assert http(host, "GET", "/metrics")[0] == 404

        with loader_server(self.binary, self.directory, self.env) as host:
            def request(gateway, shard=7, boot="boot", authentication=headers):
                return http(host, "POST", path,
                            json.dumps({"shard": shard, "gateway_id": gateway, "boot_id": boot}),
                            authentication)

            assert request("slow", authentication={})[0] == 401
            assert request("slow", authentication={"Authorization": "Bearer wrong"})[0] == 401
            assert request("slow", shard=8)[0] == 400
            assert request("slow", shard="7")[0] == 400
            assert request("../slow")[0] == 400

            def floor(gateway):
                status, body = request(gateway)
                assert status == 200, (status, body)
                value = json.loads(body)["flush_floor_ns"]
                assert isinstance(value, str) and value.isdecimal(), body
                return int(value)

            slow_floor = floor("4294967295")
            fast_floor = floor("fast")
            assert floor("4294967295") == slow_floor <= fast_floor
            boot = "boot"
            prefix = f"segments/7/4294967295/{boot}/"
            delayed_key = STORE["slot"](prefix, 1)
            with STORE["drop_put"](self.host, delayed_key) as (proxy, release, _):
                self.command("append", 7, "4294967295", boot, 0, host=proxy,
                             error="outcome unknown")
                self.command("append", 7, "fast", boot, 0, expect="APPENDED")
                self.command("append", 7, "fast", boot, 1, expect="APPENDED")
                self.command("append", 7, "unregistered", boot, 0, expect="APPENDED")
                wait_for(lambda: len(self.claims(7, "fast")) == 2)
                fast = self.claims(7, "fast")
                epoch, holder = self.db.query(
                    "SELECT lease_epoch, lease_holder FROM loader_shards WHERE shard_id = 7").split("|")
                assert self.watermark(7) == slow_floor
                assert self.cursor(7, "fast") == "2|0|"
                for ordinal in fast:
                    self.command("settle", 7, holder, epoch, ordinal, fast_floor + 10,
                                 "false", expect="SETTLED")
                assert self.claims(7, "4294967295") == self.claims(7, "unregistered") == []
                assert self.watermark(7) == slow_floor
                assert release() == 200
                wait_for(lambda: self.claims(7, "4294967295"))
                slow, = self.claims(7, "4294967295")
                assert slow > fast[1] > fast[0]
                assert self.watermark(7) == slow_floor
                self.command("settle", 7, holder, epoch, slow, fast_floor + 20,
                             "true", expect="SETTLED")
                wait_for(lambda: self.cursor(7, "4294967295") == "1|1|clean")
                assert self.watermark(7) == fast_floor + 10
                self.command("append", 7, "4294967295", boot, 1, expect="OCCUPIED")
                assert self.claims(7, "fast") == fast
                assert self.claims(7, "4294967295") == [slow]
        return slow

    def late_write_wins(self, earlier_ordinal):
        floor = self.register(8, "late", "boot")
        epoch = self.lease(8, "current")
        args = ("discover", 8, "late", "boot", "current", epoch, "true")
        delayed_key = STORE["slot"]("segments/8/late/boot/", 1)
        with STORE["drop_put"](self.host, delayed_key) as (proxy, release, _):
            self.command("append", 8, "late", "boot", 0, host=proxy, error="outcome unknown")

            def land_delayed_write():
                assert release() == 200

            with before_list_response(self.host, land_delayed_write) as proxy:
                self.command(*args, host=proxy, expect="ACTIVE")
            assert self.cursor(8, "late") == "0|0|"
            assert self.watermark(8) == floor

        self.command(*args, expect="ACTIVE")
        ordinal, = self.claims(8, "late")
        assert ordinal > earlier_ordinal
        self.command(*args, expect="ACTIVE")
        assert self.cursor(8, "late") == "1|0|"
        self.command("settle", 8, "current", epoch, ordinal, floor + 1, "false", expect="SETTLED")
        self.command(*args, expect="ENDED")
        assert self.cursor(8, "late") == "1|1|terminal"
        assert self.db.query("SELECT terminal_evidence FROM loader_streams WHERE shard_id = 8") == (
            STORE["slot"]("segments/8/late/boot/", 2))
        self.command("append", 8, "late", "boot", 1, expect="OCCUPIED")
        assert self.watermark(8) == floor + 1

    def stale_write_rejected(self):
        floor = self.register(9, "stale", "boot")
        self.register(9, "empty", "boot")
        epoch = self.lease(9, "old")
        self.command("append", 9, "stale", "boot", 0, expect="APPENDED")

        def take_lease():
            self.db.query("UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = 9")
            assert self.lease(9, "new") == epoch + 1

        with before_list_response(self.host, take_lease) as proxy:
            self.command("discover", 9, "stale", "boot", "old", epoch, "false", host=proxy,
                         error="loader lease is stale or expired")
        assert self.cursor(9, "stale") == "0|0|"
        self.command("discover", 9, "empty", "boot", "old", epoch, "true",
                     error="loader lease is stale or expired")
        self.command("append", 9, "empty", "boot", 0, expect="APPENDED")
        self.command("discover", 9, "stale", "boot", "new", epoch + 1, "false", expect="ACTIVE")
        ordinal, = self.claims(9, "stale")
        self.command("settle", 9, "old", epoch, ordinal, floor + 1, "false",
                     error="loader lease is stale or expired")
        assert self.cursor(9, "stale") == "1|0|"
        assert self.watermark(9) == floor

    def gaps_pin_stream(self):
        floor = self.register(10, "gap", "boot")
        epoch = self.lease(10, "current")
        self.command("append", 10, "gap", "boot", 1, expect="APPENDED")
        self.command("discover", 10, "gap", "boot", "current", epoch, "true",
                     error="noncontiguous stream listing")
        assert self.cursor(10, "gap") == "0|0|"
        first_seen = self.db.query("""
            SELECT discovered_at FROM loader_unclaimed_segments
            WHERE shard_id = 10 AND gateway_id = 'gap' AND segment_no = 2
        """)
        assert first_seen
        self.db.query("UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = 10")
        epoch = self.lease(10, "replacement")
        self.command("discover", 10, "gap", "boot", "replacement", epoch, "true",
                     error="noncontiguous stream listing")
        assert self.db.query("SELECT discovered_at FROM loader_unclaimed_segments WHERE shard_id = 10") == first_seen
        assert self.watermark(10) == floor
        self.command("append", 10, "gap", "boot", 0, expect="APPENDED")
        self.command("discover", 10, "gap", "boot", "replacement", epoch, "false", expect="ACTIVE")
        assert self.cursor(10, "gap") == "2|0|"
        assert self.db.query("SELECT count(*) FROM loader_unclaimed_segments WHERE shard_id = 10") == "0"


    def require_exact_marker(self):
        self.register(11, "valid", "boot")
        self.register(11, "extra", "boot")
        epoch = self.lease(11, "current")
        for gateway in ("valid", "extra"):
            self.command("seal", 11, gateway, "boot", 0, expect="SEALED")
        self.command("append", 11, "extra", "boot", 1, expect="APPENDED")
        self.command("discover", 11, "extra", "boot", "current", epoch, "false",
                     error="stream has slots after its close marker")
        assert self.cursor(11, "extra") == "0|0|"
        self.command("discover", 11, "valid", "boot", "current", epoch, "false", expect="ENDED")
        assert self.cursor(11, "valid") == "0|0|terminal"
        self.command("append", 11, "valid", "boot", 0, expect="OCCUPIED")

    def lease_watchdog(self):
        self.db.query("""
            ALTER FUNCTION public.loader_confirm_lease(integer, text) RENAME TO fixture_confirm_lease;
            CREATE FUNCTION public.loader_confirm_lease(shard integer, holder text) RETURNS bigint
            LANGUAGE plpgsql AS $$
            DECLARE remaining bigint := public.fixture_confirm_lease(shard, holder);
            BEGIN
                IF remaining > 0 AND NOT pg_try_advisory_xact_lock(441) THEN
                    remaining := least(remaining, 1000000000);
                    PERFORM pg_advisory_xact_lock(441);
                END IF;
                RETURN remaining;
            END;
            $$;
        """)
        assert self.lease(12, "blocker") == 1
        with tempfile.TemporaryDirectory(prefix="bind-notify-") as directory, socket.socket(
            socket.AF_UNIX, socket.SOCK_DGRAM
        ) as receiver:
            path = str(Path(directory) / "notify")
            receiver.bind(path)
            env = {**self.env, "BIND_SHARD_ID": "12", "NOTIFY_SOCKET": path, "WATCHDOG_USEC": "60000000"}
            env.pop("WATCHDOG_PID", None)
            with loader_server(self.binary, self.directory, env):
                expect_no_notification(receiver)

                self.db.query("UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = 12")
                receiver.settimeout(5)
                assert receiver.recv(128) == b"READY=1\nWATCHDOG=1"
                assert receiver.recv(128) == b"WATCHDOG=1"

                with subprocess.Popen(self.db.psql("bind_test_admin", "bind_test"), stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, text=True) as blocking:
                    blocking.stdin.write("SELECT pg_advisory_lock(441);\n\\echo locked\n")
                    blocking.stdin.flush()
                    try:
                        assert next(line.strip() for line in blocking.stdout if line.strip()) == "locked"
                        wait_for(lambda: self.db.query("""
                            SELECT 1 FROM pg_stat_activity WHERE usename = 'bind_loader'
                                AND wait_event = 'advisory' AND query LIKE '%loader_confirm_lease%'
                        """))
                        receiver.setblocking(False)
                        try:
                            while receiver.recv(128):
                                pass
                        except BlockingIOError:
                            pass
                        epoch = int(self.db.query("""
                            BEGIN;
                            UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = 12;
                            SELECT loader_acquire_lease(12, 'successor', 120000);
                            COMMIT;
                        """))
                        assert epoch == 3
                        time.sleep(1.1)
                    finally:
                        blocking.stdin.close()
                expect_no_notification(receiver)


def expect_no_notification(receiver):
    receiver.settimeout(2.2)
    try:
        message = receiver.recv(128)
    except TimeoutError:
        return
    raise AssertionError(f"unexpected systemd notification {message!r}")


def main():
    meshc = os.environ.get("MESHC_BIN", "meshc")
    with tempfile.TemporaryDirectory(prefix="bind-loader-") as directory:
        subprocess.run([HERE.parent / "notify/build.sh"], check=True, timeout=30)
        binary, driver = (Path(directory) / name for name in ("loader", "driver"))
        for project, output in [(HERE.parent, binary), (HERE / "driver", driver)]:
            subprocess.run([meshc, "build", project, "--output", output], check=True, timeout=120)

        with METADATA["Postgres"](directory) as db, STORE["minio"](Path(directory), None) as store:
            db.query("CREATE ROLE bind_gateway LOGIN; CREATE ROLE bind_loader LOGIN", database="postgres")
            db.query("CREATE DATABASE bind_test", database="postgres")
            sql = METADATA["MIGRATIONS"] / f"{METADATA['MIGRATION']}.up.sql"
            db.query(sql.read_text())
            sql = METADATA["MIGRATIONS"] / "20261126230809_loader_segment_discovery.up.sql"
            db.query(sql.read_text())
            sql = METADATA["MIGRATIONS"] / "20261126230811_loader_lease_confirmation.up.sql"
            db.query(sql.read_text())
            assert db.query("SELECT loader_confirm_lease(12, 'missing') IS NULL") == "t"
            db.query("SELECT loader_confirm_lease(12, 'missing')", role="bind_gateway", error="42501")
            check = Check(db, directory, binary, driver, store)
            earlier_ordinal = check.service()
            print("PASS health-only default, authenticated registration, delayed PUT, ordinals and watermark")
            check.late_write_wins(earlier_ordinal)
            print("PASS late PUT wins close race, settlement precedes marker and terminal retirement")
            check.stale_write_rejected()
            print("PASS lease takeover during LIST fences claims, closing and settlement")
            check.gaps_pin_stream()
            print("PASS a gap pins the stream, preserves discovery time across lease takeover and clears on claim")
            check.require_exact_marker()
            print("PASS a retained marker recovers retirement and a marker with a successor pins the stream")
            check.lease_watchdog()
            print("PASS notify socket receives READY and WATCHDOG only with a live lease, even after a stale reply")


if __name__ == "__main__":
    main()
