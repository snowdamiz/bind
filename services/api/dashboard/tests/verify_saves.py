#!/usr/bin/env python3
"""Verify authenticated saves and publication races with disposable databases."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from copy import deepcopy
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
from urllib.parse import parse_qsl, urlsplit

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE.parents[1] / "dashboard_query/tests"))
from verify import PRICE, order_query, prepare_registry, seed_events
from verify_logs import (
    CLIENT_HEADER, FOREIGN, ORIGIN, PROJECT, RESTRICTED, ROOT, TEMPLATE, USER_ID, VISIBLE_ORG,
    api_process, append_deletion, call, clickhouse, cors, database, login, mock_email, open_port,
    provision, seed, status,
)
from native_clickhouse import native_clickhouse


@contextmanager
def reader_witness(engine):
    ready, release = Event(), Event()
    observed = []

    class Reader(BaseHTTPRequestHandler):
        def do_POST(self):
            query = self.rfile.read(int(self.headers["Content-Length"])).decode()
            params = dict(parse_qsl(urlsplit(self.path).query))
            code, payload, _ = engine.raw(query, params=params,
                                          user=self.headers.get("X-ClickHouse-User"),
                                          password=self.headers.get("X-ClickHouse-Key"))
            observed.append((self.headers.get("X-ClickHouse-User"), params, code))
            if not release.is_set():
                ready.set()
                release.wait(4)
            body = payload.encode()
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    release.set()
    with ThreadingHTTPServer(("127.0.0.1", 0), Reader) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", observed, ready, release
        finally:
            release.set()
            server.shutdown()
            thread.join()


def apply_dashboard_migrations(sql):
    migrations = ROOT / "db/migrations/postgres"
    revisions, = migrations.glob("*_dashboard_revisions.up.sql")
    authority, = migrations.glob("*_dashboard_save_authority.up.sql")
    sql("-1", "-f", revisions)
    sql("-1", "-f", authority)
    sql("-1", "-f", authority.with_name(authority.name.replace(".up.", ".down.")))
    sql("-1", "-f", authority)


def fixture(current):
    schema = ROOT / "lib/query/schema/fixtures/valid"
    item = json.loads((schema / "item-section7-timeseries.json").read_text())
    item.pop("provenance")
    item["ownership"]["origin"] = "user"
    item["query"] = order_query(current - timedelta(hours=1), current + timedelta(hours=1))
    item["query"]["measures"] = [{"name": "revenue", "agg": "sum", "field": PRICE}]
    scalar = json.loads((schema / "item-metric-tile-scalar.json").read_text())
    scalar["ownership"]["origin"] = "user"
    scalar.pop("provenance", None)
    scalar["query"] = deepcopy(item["query"])
    scalar["query"]["kind"] = "scalar"
    scalar["query"]["time"].pop("interval")
    snapshot = {
        "spec_version": 1, "items": [item, scalar],
        "pages": [{"id": "pg_Overview", "title": "Overview", "sections": [{
            "id": "sec_Main", "title": "Sales", "items": [item["id"], scalar["id"]],
        }]}],
    }
    return snapshot


def verify(port, cookie, csrf, sql, current, observed, ready, release):
    path = f"/v1/projects/{PROJECT}/dashboard"
    candidate = fixture(current)
    membership = f"WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'"
    field = f"WHERE project_id = {PROJECT} AND id = '{PRICE}'"

    def save(snapshot=candidate, expected=None, route=path, **options):
        body = {"expected_revision": expected, "snapshot": snapshot}
        return call(port, "POST", route, body, **({"cookie": cookie, "csrf": csrf} | options))

    def stored():
        return sql("-c", f"""
          SELECT (SELECT head_revision FROM dashboards WHERE project_id = {PROJECT}),
                 (SELECT count(*) FROM dashboard_revisions),
                 (SELECT count(*) FROM dashboard_changelog)
        """)

    status(save(cookie=None), 401, "unauthenticated")
    status(save(csrf="wrong"), 403, "csrf_mismatch")
    status(save(origin="https://other.bind.example"), 403, "origin_mismatch")
    for blocked in (FOREIGN, RESTRICTED):
        status(save(route=f"/v1/projects/{blocked}/dashboard"), 404, "project_not_found")
    for invalid in (0, "01", "9223372036854775808"):
        status(save(expected=invalid), 400, "invalid_dashboard_save")
    sql("-c", f"UPDATE memberships SET role = 'viewer' {membership}")
    status(save(), 403, "dashboard_edit_denied")
    sql("-c", f"UPDATE memberships SET role = 'member' {membership}")
    retired = deepcopy(candidate)
    retired["items"][0]["query"]["measures"][0]["field"] = "fld_Retired"
    _, denied = status(save(retired), 422, "dashboard_save_invalid_snapshot")
    assert "fld_Retired" in denied["error"]["fix"], denied
    assert not observed and stored() == "|0|0", (observed, stored())
    print("PASS authorization, CSRF, closed input and retired fields before ClickHouse")

    headers, first = status(save(), 200)
    cors(headers)
    assert first == {"revision": "1"} and stored() == "1|1|1"
    assert len(observed) == 2
    assert all(user == "bind_dash" and code == 200 and params["SQL_bind_project"] == PROJECT
               and params["readonly"] == "1" for user, params, code in observed)
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT}"))
    for item in saved["items"]:
        query, = item["validation"]["queries"]
        assert 0 < len(query["sample_rows"]) <= 10 and query["rows_read"] > 0, query
        assert sum(int(row["m0"]) for row in query["sample_rows"] if row["m0"] is not None) == 9007199254741052
    _, read = status(call(port, "GET", path, cookie=cookie), 200)
    assert read["revision"] == "1" and read["snapshot"]["items"] == candidate["items"]
    _, changelog = status(call(port, "GET", path + "/changelog", cookie=cookie), 200)
    entry, = changelog["entries"]
    assert entry["actor"] == {"kind": "user", "id": USER_ID} and entry["trigger"] == "manual_edit"
    assert [change["op"] for change in entry["changes"]] == ["add_item", "add_item", "add_page"]
    print("PASS scoped live Series and scalar reads, samples and immutable revision/changelog")

    edited = deepcopy(candidate)
    edited["pages"][0]["title"] = "Commerce"
    assert status(save(edited, "1"), 200)[1] == {"revision": "2"}
    status(save(expected="1"), 409, "dashboard_save_stale_head")
    assert stored() == "2|2|2"
    assert sql("-c", "SELECT changes->0->>'op' FROM dashboard_changelog WHERE revision = 2") == "change_page"

    def race(mutate, expected_status, expected_code):
        ready.clear()
        release.clear()
        with ThreadPoolExecutor(max_workers=1) as requests:
            pending = requests.submit(save, edited, "2")
            try:
                assert ready.wait(3), "no completed database read reached the witness"
                mutate()
            finally:
                release.set()
            status(pending.result(timeout=5), expected_status, expected_code)
        assert stored() == "2|2|2"

    race(lambda: sql("-c", f"UPDATE registry_fields SET retired_at = now() {field}"),
         409, "dashboard_save_authority_changed")
    sql("-c", f"UPDATE registry_fields SET retired_at = NULL {field}")
    race(lambda: sql("-c", f"UPDATE memberships SET role = 'viewer' {membership}"),
         403, "dashboard_edit_denied")
    sql("-c", f"UPDATE memberships SET role = 'member' {membership}")
    race(lambda: append_deletion(sql, 2, "record_ids", [5]), 409, "dashboard_save_authority_changed")
    race(lambda: sql("-c", f"DELETE FROM sessions WHERE user_id = '{USER_ID}'"), 401, "unauthenticated")
    print("PASS stale head and in-flight registry, membership, deletion and session changes")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-save-api-") as temp:
        work = Path(temp)
        api = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", api],
                       check=True, timeout=150)
        engine = native_clickhouse(work) if os.environ.get("CLICKHOUSE_BIN") else clickhouse()
        with database(work) as (url, sql), mock_email() as mail, engine as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}")
            provision(sql)
            current = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
            current -= timedelta(days=2)
            previous = current - timedelta(days=30)
            ids = prepare_registry(sql, current)
            apply_dashboard_migrations(sql)
            password = secrets.token_hex(24)
            seed(ch, password)
            seed_events(ch, ids, current, previous)
            (work / "email_api_key").write_text("fixture-server-token\n")
            (work / "clickhouse_password").write_text(password + "\n")
            mail.release.set()
            with reader_witness(ch) as (endpoint, observed, ready, release):
                env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
                env.update({
                    "CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                    "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE), "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                    "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example", "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                    "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email", "BIND_APP_ORIGIN": ORIGIN,
                    "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576", "BIND_CLICKHOUSE_URL": endpoint,
                })
                port = open_port()
                with api_process(api, env, port):
                    cookie, csrf = login(port, mail)
                    verify(port, cookie, csrf, sql, current, observed, ready, release)


if __name__ == "__main__":
    main()
