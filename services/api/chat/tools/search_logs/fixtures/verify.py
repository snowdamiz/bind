#!/usr/bin/env python3
"""Run search_logs with the checked contract, PostgreSQL scope, and ClickHouse chat role."""

from contextlib import contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import parse_qsl, urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[5]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "services/api/tests"))
from verify_auth import HIDDEN_ORG
from verify_logs import (
    FOREIGN, PROJECT, USER_ID, VISIBLE_ORG, U64_MAX, U64_BEFORE_MAX,
    append_deletion, clickhouse, database, provision, provision_logs_authority,
)

PEER = "80000000-0000-4000-8000-000000000001"
THREAD = "80000000-0000-4000-8000-000000000002"
PEER_THREAD = "80000000-0000-4000-8000-000000000003"
DAY = 86_400_000_000_000
SECOND = 1_000_000_000
CAP_BODY = "cap " + "a" * 495 + "😀" + "z" * 300
INVALID = {"error": "invalid_search_logs"}
DENIED = {"error": "chat_scope_denied"}
CHANGED = {"error": "search_logs_scope_changed"}
UNAVAILABLE = {"error": "search_logs_unavailable"}


def provision_scope(sql):
    provision(sql)
    provision_logs_authority(sql)
    migrations = ROOT / "db/migrations/postgres"
    threads, = migrations.glob("*_chat_threads.up.sql")
    retention, = migrations.glob("*_chat_log_retention.up.sql")
    sql("-1", "-f", threads, "-f", retention)
    sql("-1", "-f", retention.with_name(retention.name.replace(".up.sql", ".down.sql")), "-f", retention)
    policy = json.dumps({
        PROJECT: {"registry_empty": True, "logs_retention_days": 45},
        FOREIGN: {"registry_empty": True, "logs_retention_days": 1},
    })
    sql("-c", f"""
        INSERT INTO users(id) VALUES ('{PEER}');
        INSERT INTO memberships(org_id, user_id, role) VALUES ('{HIDDEN_ORG}', '{PEER}', 'viewer');
        INSERT INTO chat_threads(project_id, user_id, id, first_request_id) VALUES
          ({PROJECT}, '{USER_ID}', '{THREAD}', gen_random_uuid()),
          ({FOREIGN}, '{PEER}', '{PEER_THREAD}', gen_random_uuid());
        INSERT INTO loader_raw_snapshots(version, projects) VALUES (1, '{policy}'::jsonb);
    """)


def verify_retention_authority(sql):
    assert sql("-c", """
        SELECT has_function_privilege('bind_api', 'public.chat_logs_retention_days(bigint)', 'EXECUTE'),
               has_function_privilege('bind_loader', 'public.chat_logs_retention_days(bigint)', 'EXECUTE'),
               has_table_privilege('bind_api', 'public.loader_raw_snapshots', 'SELECT')
    """) == "t|f|f"

    def days(project=PROJECT, org=VISIBLE_ORG, user=USER_ID, requested=PROJECT):
        return sql("-c", f"""
            BEGIN; SET LOCAL ROLE bind_api;
            SET LOCAL bind.project_id = '{project}';
            SET LOCAL bind.org_id = '{org}';
            SET LOCAL bind.user_id = '{user}';
            SELECT days FROM public.chat_logs_retention_days({requested});
            ROLLBACK;
        """)

    assert days() == "45"
    assert days(project=FOREIGN, org=HIDDEN_ORG, user=PEER, requested=FOREIGN) == "1"
    assert days(user=PEER) == days(org=HIDDEN_ORG) == days(requested=FOREIGN) == ""
    assert days(project=FOREIGN, org=HIDDEN_ORG, requested=FOREIGN) == ""
    for number, invalid in enumerate(('"45"', '1.5', '0', '65536', 'null'), start=20):
        sql("-c", f"""
            INSERT INTO loader_raw_snapshots(version, projects)
            SELECT {number}, jsonb_set(projects, '{{{PROJECT},logs_retention_days}}', '{invalid}'::jsonb)
            FROM loader_raw_snapshots WHERE version = 1
        """)
        assert days() == ""
    sql("-c", "DELETE FROM loader_raw_snapshots WHERE version >= 20")
    print("PASS deployed retention reader requires current tenant scope and a valid published policy")


def stamp(ns):
    seconds, fraction = divmod(ns, 10**9)
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S") + f".{fraction:09}"


def seed(ch, password):
    ch.execute(f"CREATE USER bind_chat IDENTIFIED WITH sha256_password BY '{password}' DEFAULT ROLE bind_chat_role")
    ch.execute("CREATE USER fixture_storage_admin IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    ch.execute("SYSTEM STOP TTL MERGES bind.logs")
    cutoff = int(ch.execute("SELECT toUnixTimestamp(now()) - 60")) * 10**9 + 123

    def row(seq, at, body, project=PROJECT, **overrides):
        return dict(project_id=int(project), ts=stamp(at), rec_seq=str(seq), body=body, severity=17,
                    template_id=U64_MAX, event_id=U64_BEFORE_MAX,
                    **({"env": "prod", "service": "api", "release": "v1", "retention_days": 90} | overrides))

    mixed = cutoff - 2 * DAY
    rows = [
        row(U64_MAX, cutoff - 1, "first\r\nline", service="api\u202ein", env="p\x00rod", release="v\t1"),
        row(1, cutoff, "at cutoff"),
        row(2, cutoff - DAY, "start boundary"),
        row(3, cutoff - DAY - 1, "too old for default"),
        row(4, cutoff - 45 * DAY, "retention boundary"),
        row(5, cutoff - 45 * DAY - 1, "expired by policy"),
        row(6, cutoff - 1, "second tenant canary", FOREIGN),
        row(7, cutoff - DAY - 1, "outside second tenant retention", FOREIGN),
        row(8, cutoff - 44 * DAY, "inside retention"),
        row(30, mixed + 3 * SECOND, "lease scope newest"),
        row(31, mixed + 2 * SECOND, "lease scope legacy", retention_days=3),
        row(32, mixed + SECOND, "lease scope lookahead", retention_days=3),
        row(33, mixed, "lease scope still on disk", retention_days=2),
    ] + [row(1000 + n, cutoff - 2, CAP_BODY, retention_days=2 if n == 1 else 90) for n in range(201)]
    ch.execute("INSERT INTO bind.logs FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)),
               user="fixture_storage_admin")
    ch.execute(f"""
        INSERT INTO bind.logs (project_id, ts, rec_seq, body, retention_days)
        SELECT {PROJECT}, toDateTime64('{stamp(cutoff - 4 * DAY)}', 9, 'UTC'),
               2000 + number, concat('oversized ', repeat('x', 45000)), 90
        FROM numbers(201)
    """, user="fixture_storage_admin")
    assert ch.execute(f"""
        SELECT count() FROM bind.logs
        WHERE project_id = {PROJECT} AND rec_seq = 33 AND toDateTime(ts) + toIntervalDay(retention_days) <= now()
    """, user="fixture_storage_admin") == "1"
    return cutoff


@contextmanager
def witness(ch):
    requests = []
    before_reply = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            statement = self.rfile.read(int(self.headers["Content-Length"])).decode()
            params = dict(parse_qsl(urlsplit(self.path).query, keep_blank_values=True))
            user = self.headers["X-ClickHouse-User"]
            status, body, _ = ch.raw(statement, params=params, user=user,
                                     password=self.headers.get("X-ClickHouse-Key"), timeout=10)
            requests.append((statement, params, user, status))
            if before_reply:
                before_reply.pop()(body)
            payload = body.encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/", requests, before_reply
        finally:
            server.shutdown()
            thread.join()


def verify(run, hold, cutoff, sql):
    first = run({"text": "first line", "limit": 1}, reads=1)
    expected = dict(ts_ns=str(cutoff - 1), severity=17, service="api in", template_id=U64_MAX,
                    event_id=U64_BEFORE_MAX, body="first line")
    assert first["model"] == dict(rows=[expected], row_count=1, truncated=False), first
    web = expected | dict(body="first\r\nline", env="p rod", release="v 1", rec_seq=U64_MAX)
    assert first["web"] == dict(rows=[web], row_count=1, truncated=False)
    assert first["deadline"] == str(cutoff - 123 + 45 * DAY)
    assert run({"text": "start boundary"}, reads=1)["model"]["rows"][0]["ts_ns"] == str(cutoff - DAY)
    empty = dict(rows=[], row_count=0, truncated=False, count_scanned=203)
    no_match = run({"text": "second tenant canary"}, reads=2)
    assert no_match == dict(model=empty, web=empty, deadline=str(cutoff - 123 + 2 * DAY)), no_match
    assert run({"text": "at cutoff"}, reads=2)["model"] == empty
    assert run({"text": "too old for default"}, reads=2)["model"] == empty

    peer = dict(project=FOREIGN, org=HIDDEN_ORG, user=PEER, thread=PEER_THREAD)
    assert run({"text": "second tenant canary"}, reads=1, **peer)["model"]["rows"][0]["body"] == "second tenant canary"
    assert run({"text": "first line"}, reads=2, **peer)["model"]["count_scanned"] == 1
    assert run({}, project=FOREIGN, org=HIDDEN_ORG) == DENIED
    assert run({}, thread=PEER_THREAD) == DENIED
    assert run({"project_id": FOREIGN}) == {"error": "invalid_arguments"}
    assert run({}, tool="get_dashboard") == INVALID

    lower = str(cutoff - 45 * DAY)
    at_retention = {"time": {"from_ns": lower, "until_ns": str(int(lower) + 1)}}
    zero = dict(rows=[], row_count=0, truncated=False, count_scanned=0)
    assert run(at_retention, reads=2) == dict(model=zero, web=zero, deadline=None)
    inside_retention = {"time": {"range": "45d"}, "text": "inside retention"}
    exact = {"time": {"from": stamp(cutoff - 1).replace(" ", "T") + "Z",
                      "until": stamp(cutoff).replace(" ", "T") + "Z"}}
    assert run(exact, reads=1)["model"]["rows"] == [expected]
    inside = run(inside_retention, reads=1)
    assert inside["model"]["rows"][0]["body"] == "inside retention"
    assert inside["deadline"] == str(cutoff - 123 + DAY)
    assert run({"time": {"range": "2d"}}, **peer) == INVALID
    assert run({"time": {"from_ns": str(int(lower) - 1), "until_ns": str(cutoff)}}) == INVALID
    assert run({"time": {"from_ns": str(cutoff - 1), "until_ns": str(cutoff + 1)}}) == INVALID
    assert run({"time": {"range": "1h", "interval": "1m"}}) == INVALID
    assert run({"filters": [{"field": "env", "op": "eq", "value": "prod", "extra": False}]}) == INVALID

    filt = {"field": "severity", "op": "in", "value": list(range(16, 32))}
    maximum = run({"text": "cap", "limit": 200, "filters": [filt] * 16}, reads=1)
    assert maximum["model"]["row_count"] == len(maximum["model"]["rows"]) == 20
    assert {row["body"] for row in maximum["model"]["rows"]} == {"cap " + "a" * 495}
    assert maximum["web"]["row_count"] == len(maximum["web"]["rows"]) == 200
    assert {row["body"] for row in maximum["web"]["rows"]} == {CAP_BODY}
    assert [row["rec_seq"] for row in maximum["web"]["rows"]] == [str(n) for n in range(1200, 1000, -1)]
    assert maximum["model"]["truncated"] and maximum["web"]["truncated"]
    assert maximum["deadline"] == str(cutoff - 123 + 2 * DAY)
    assert run({"limit": 201}) == {"error": "invalid_argument"}
    assert run({"filters": [filt] * 17}) == {"error": "invalid_argument"}
    assert run({"text": "é" * 129}) == INVALID
    big = {"field": "service", "op": "contains", "value": "a" * 256}
    assert run({"filters": [big] * 16}) == INVALID
    assert run({"text": "oversized", "time": {"range": "5d"}}, reads=1) == UNAVAILABLE
    assert run({}, reads=1, password="wrong-fixture-password", status=403) == UNAVAILABLE
    print("PASS exact timestamps and metadata, zero-match scoped count, two tenants, retention and query/response bounds")

    mixed = cutoff - 2 * DAY

    def window(start, until):
        return {"from_ns": str(start), "until_ns": str(until)}

    scoped = {"time": window(mixed, mixed + 4 * SECOND)}
    first_page = run(scoped | {"text": "lease scope", "limit": 2}, reads=1)
    assert first_page["web"]["truncated"], first_page
    assert [row["rec_seq"] for row in first_page["web"]["rows"]] == ["30", "31"], first_page
    assert first_page["deadline"] == str(mixed - 123 + 2 * SECOND + 3 * DAY), first_page
    unmatched = run(scoped | {"text": "missing"}, reads=2)
    count = zero | {"count_scanned": 3}
    assert unmatched == dict(model=count, web=count, deadline=str(mixed - 123 + SECOND + 3 * DAY)), unmatched
    for bounds in ((mixed, mixed + 1), (mixed + 1, mixed + 2)):
        assert run({"time": window(*bounds)}, reads=2) == dict(model=zero, web=zero, deadline=None)
    print("PASS mixed storage TTLs, UTC second floor, stale parts, surfaced rows, and zero-candidate evidence")

    def delete_held_row(body):
        assert json.loads(body)["data"][0]["seq"] == U64_MAX
        assert append_deletion(sql, 981, "record_ids", [U64_MAX, 32]) == "1"

    hold.append(delete_held_row)
    assert run({"text": "first line"}, reads=1) == CHANGED
    assert run({"text": "first line"}, reads=2)["model"]["count_scanned"] == 202
    reduced = run(scoped | {"text": "missing"}, reads=2)
    assert reduced["model"]["count_scanned"] == 2 and reduced["deadline"] == first_page["deadline"], reduced

    def shorten_retention(body):
        assert json.loads(body)["rows"] == 1
        sql("-c", f"""
            INSERT INTO loader_raw_snapshots(version, projects)
            SELECT 2, jsonb_set(projects, ARRAY['{PROJECT}', 'logs_retention_days'], '1')
            FROM loader_raw_snapshots WHERE version = 1
        """)

    hold.append(shorten_retention)
    assert run(inside_retention, reads=1) == CHANGED
    assert run(at_retention) == INVALID
    sql("-c", f"""
        INSERT INTO loader_raw_snapshots(version, projects)
        SELECT 3, projects - '{FOREIGN}' FROM loader_raw_snapshots WHERE version = 2
    """)
    assert run({}, **peer) == UNAVAILABLE
    assert append_deletion(sql, 982, "project") == "2"
    assert run({}) == DENIED
    print("PASS held ClickHouse results discarded after deletion or policy changes, exclusions and tombstone applied")


def main():
    subprocess.run(["docker", "image", "inspect", "clickhouse/clickhouse-server:26.3.72.6"],
                   stdout=subprocess.DEVNULL, check=True, timeout=10)
    with TemporaryDirectory(prefix="bind-chat-search-logs-") as tmp:
        work = Path(tmp)
        package = work / "mesh"
        shutil.copytree(HERE / "mesh", package)
        manifest = package / "mesh.toml"
        manifest.write_text(manifest.read_text().replace('"../.."', json.dumps(str(HERE.parent))))
        executable = work / "search-logs"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", executable],
                       check=True, timeout=120)
        with database(work) as (url, sql), clickhouse() as ch, witness(ch) as (endpoint, requests, hold):
            assert sql("-c", "SHOW server_version").split()[0] == "17.11"
            assert ch.execute("SELECT version()") == "26.3.72.6"
            provision_scope(sql)
            verify_retention_authority(sql)
            password = secrets.token_hex(16)
            cutoff = seed(ch, password)

            def run(arguments, *, reads=0, project=PROJECT, org=VISIBLE_ORG, user=USER_ID,
                    thread=THREAD, status=200, **overrides):
                requests.clear()
                env = os.environ | dict(
                    FIXTURE_DATABASE_URL=url.replace("//postgres@", "//bind_api@"),
                    FIXTURE_CLICKHOUSE=endpoint, FIXTURE_PASSWORD=overrides.get("password", password),
                    FIXTURE_PROJECT=project, FIXTURE_ORG=org, FIXTURE_USER=user, FIXTURE_THREAD=thread,
                    FIXTURE_CUTOFF_NS=str(cutoff), FIXTURE_ARGUMENTS=json.dumps(arguments),
                    FIXTURE_TOOL=overrides.get("tool", "search_logs"),
                )
                result = json.loads(subprocess.check_output([executable], env=env, text=True, timeout=18))
                assert len(requests) == reads and not hold, (arguments, requests, result)
                for statement, params, account, code in requests:
                    assert (account, code) == ("bind_chat", status), (account, code, status)
                    assert params["SQL_bind_project"] == params["quota_key"] == project
                    assert params["readonly"] == "1" and f"WHERE project_id = {project} AND" in statement
                return result

            verify(run, hold, cutoff, sql)
    print("PASS pinned Mesh search_logs on PostgreSQL 17.11 and ClickHouse 26.3.72.6")


if __name__ == "__main__":
    main()
