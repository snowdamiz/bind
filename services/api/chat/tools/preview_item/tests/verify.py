#!/usr/bin/env python3
"""Exercise the native chat preview against disposable PostgreSQL and ClickHouse."""

from contextlib import contextmanager
from copy import deepcopy
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time
from urllib.parse import parse_qsl, urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[5]
EXECUTION = runpy.run_path(str(ROOT / "services/worker/dashboard/execution/tests/verify.py"))
SAVE = EXECUTION["SAVE"]
USER = "34695e78-e5fb-4cf2-b3d9-899ca940d8a4"
THREAD = "1d2fb8dc-2ddb-4fe0-b08e-b7fa39a04eab"
PEER = "67bdd04b-35a6-49ed-8240-2ba04d2178f9"
PEER_THREAD = "72ad4266-48e3-4031-8b9c-9a42eca889c2"


def item(**options):
    fixture = ROOT / "lib/query/schema/fixtures/valid/item-section7-timeseries.json"
    draft = json.loads(fixture.read_text())
    draft.pop("id")
    draft.pop("provenance")
    draft["query"] = EXECUTION["candidate"]("preview", **options)["query"]
    return draft


def note(draft, bindings=2):
    query = deepcopy(draft["query"])
    query["kind"] = "scalar"
    query["time"].pop("interval")
    query.pop("group_by")
    draft = {key: value for key, value in draft.items() if key not in ("query", "link")}
    draft.update(primitive="note", config={"text": "Preview note.", "bindings": {
        f"amount{i}": {"query": query, "measure": "amount"} for i in range(bindings)
    }})
    return draft


@contextmanager
def reader(ch, *, hold=False, rows_read=None, result_rows=None):
    started, release = Event(), Event()
    requests = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            statement = self.rfile.read(int(self.headers["Content-Length"])).decode()
            params = dict(parse_qsl(urlsplit(self.path).query))
            user = self.headers["X-ClickHouse-User"]
            code, body, _ = ch.raw(statement, params=params, user=user, timeout=5)
            data = json.loads(body) if code == 200 else None
            requests.append((user, params, statement, data))
            started.set()
            if hold and not release.wait(5):
                return
            if code == 200 and (rows_read is not None or result_rows is not None):
                if rows_read is not None:
                    data["statistics"]["rows_read"] = rows_read
                if result_rows is not None:
                    data["data"] = [data["data"][0]] * result_rows
                    data["rows"] = result_rows
                body = json.dumps(data)
            payload = body.encode()
            try:
                self.send_response(code)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        worker = Thread(target=server.serve_forever)
        worker.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", requests, started, release
        finally:
            release.set()
            server.shutdown()
            worker.join()


def verify(binary, db, ch, org, other_org, cutoff):
    def launch(endpoint, draft, *, raw=None, **options):
        env = os.environ | {
            "PREVIEW_ARGUMENTS": json.dumps({"item": draft}) if raw is None else raw,
            "PREVIEW_DATABASE_URL": db.url("bind_api", "bind_test"), "PREVIEW_ORG": org,
            "PREVIEW_USER": USER, "PREVIEW_THREAD": THREAD, "PREVIEW_CUTOFF": str(cutoff),
            "PREVIEW_CLICKHOUSE": endpoint,
        } | options
        return subprocess.Popen([binary], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def finish(process):
        try:
            out, err = process.communicate(timeout=14)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
            raise
        assert process.returncode == 0, (out, err)
        return list(map(json.loads, out.splitlines()))

    def run(endpoint, draft, **options):
        with launch(endpoint, draft, **options) as process:
            return finish(process)

    def reject(result, code, *, repair, queries=6, rows=3_000_000_000):
        model, budget, policy = result
        assert model["code"] == code and set(model) == {"code", "check", "message"}, result
        assert policy == {"counts_as_repair": repair} and bool(model["check"]) == repair, result
        assert budget["queries_left"] == queries, result
        if rows is not None:
            assert budget["rows_left"] == rows, result

    draft = item()
    with reader(ch) as (endpoint, requests, _, __):
        assert run(endpoint, draft | {"id": "itm_Supplied"}) == [
            {"code": "invalid_argument", "path": "arguments.item"},
        ]
        assert run(endpoint, draft, raw='{"item":{"title":"one","title":"two"}}') == [
            {"code": "invalid_arguments", "path": "arguments"},
        ]
        reject(run(endpoint, draft | {"primitive": "pie"}), "preview_shape", repair=True)
        reject(run(endpoint, draft | {"link": {"to": "page", "page": "pg_Missing"}}),
               "preview_references", repair=True)
        for field in ("fld_OldPrice", "fld_Private", "fld_Text"):
            reject(run(endpoint, item(field=field)), "preview_references", repair=True)
        reject(run(endpoint, item(until=cutoff + 1)), "preview_compilation", repair=True)
        reject(run(endpoint, draft, PREVIEW_THREAD=PEER_THREAD), "chat_scope_denied", repair=False)
        reject(run(endpoint, draft, PREVIEW_PROJECT="2", PREVIEW_ORG=other_org), "chat_scope_denied", repair=False)
        reject(run(endpoint, note(draft), PREVIEW_QUERIES="1"), "chat_query_budget", repair=False, queries=1)
        reject(run(endpoint, draft, PREVIEW_ROWS="999999999"), "chat_query_budget", repair=False, rows=999_999_999)
        reject(run(endpoint, draft, PREVIEW_TIME_MS="-1"), "chat_query_budget", repair=False)
        static = note(draft, 0)
        assert run(endpoint, static, PREVIEW_QUERIES="0", PREVIEW_ROWS="0") == [
            {"code": "preview_valid", "fits_dashboard_limits": True},
            {"queries_left": 0, "rows_left": 0},
            static,
        ]
        assert requests == [], requests
        print("PASS contract, ItemSpec, retired/foreign/type/link references, cutoff, thread scope and budget preflight")

        model, budget, returned, result = run(endpoint, draft)
        assert model == {"code": "preview_valid", "fits_dashboard_limits": True}, model
        assert returned == draft
        assert result["binding"] == "" and sum(int(row["m0"]) for row in result["rows"]) == 42, result
        user, params, statement, data = requests[0]
        assert (user, params["SQL_bind_project"], params["readonly"], params["quota_key"]) == ("bind_chat", "1", "1", "1")
        assert int(params["param_read_until"]) == cutoff // 1_000_000 and "rec_seq NOT IN (11)" in statement
        assert budget == {"queries_left": 5, "rows_left": 3_000_000_000 - data["statistics"]["rows_read"]}
        for bad, code in ((item(env="empty"), "preview_no_data"), (item(env="zeros"), "preview_all_zero"),
                          (item(env="groups", groups=("fld_Text",)), "preview_group_limit")):
            reject(run(endpoint, bad), code, repair=True, queries=5, rows=None)

        cold = item(env="cold")
        cold["query"]["time"] = {"range": "62d", "interval": "1d"}
        assert run(endpoint, cold)[0]["code"] == "preview_valid"
        assert requests[-1][0] == "bind_chat_long"
        result = run(endpoint, note(draft))
        assert result[0]["code"] == "preview_valid" and result[1]["queries_left"] == 4, result
        assert [entry["binding"] for entry in result[3:]] == ["amount0", "amount1"], result
        assert all(sum(int(row["m0"]) for row in entry["rows"]) == 42 for entry in result[3:]), result
        print("PASS live hot/cold execution, cutoff and deletion exclusion, health, note bindings and model visibility")

    with reader(ch, rows_read=500_000_001) as (endpoint, requests, _, __):
        assert run(endpoint, draft)[0] == {"code": "preview_valid", "fits_dashboard_limits": False}
        reject(run(endpoint, note(draft), PREVIEW_ROWS="1000000000"), "chat_query_budget",
               repair=False, queries=5, rows=499_999_999)
        assert len(requests) == 2
    for limits in ({"rows_read": 1_000_000_001}, {"result_rows": 5_001}):
        with reader(ch, **limits) as (endpoint, requests, _, __):
            reject(run(endpoint, draft), "preview_execution", repair=True, queries=5, rows=2_000_000_000)
            assert len(requests) == 1
    print("PASS dashboard fit estimate, remaining turn scan budget, chat row/result caps and failure charging")

    with reader(ch, hold=True) as (endpoint, _, started, __):
        with launch(endpoint, draft, PREVIEW_TIME_MS="1800") as process:
            assert started.wait(3)
            reject(finish(process), "preview_execution", repair=True, queries=5, rows=2_000_000_000)

    with reader(ch, hold=True) as (endpoint, _, started, release):
        with launch(endpoint, draft) as process:
            try:
                assert started.wait(4)
                assert EXECUTION["exclude"](db, org, 10) == "2"
            finally:
                release.set()
            reject(finish(process), "preview_authority_changed", repair=False, queries=5, rows=None)
    assert SAVE["state"](db) == "0|0|0|0"
    print("PASS elapsed turn deadline, held-response deletion epoch fence and zero dashboard writes")


def main():
    meshc = os.environ.get("MESHC") or ROOT / ".build/toolchain/bin/meshc"
    cutoff = ((time.time_ns() - 120 * 10**9) // (3600 * 10**9) * 3600 + 19) * 10**9 + 137_000_000
    anchor = datetime.fromtimestamp(cutoff // 10**9, timezone.utc)
    with TemporaryDirectory(prefix="bind-preview-item-") as temp:
        work = Path(temp)
        executable = work / "preview"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", executable], check=True, timeout=120)
        with SAVE["POSTGRES"](work) as db, SAVE["clickhouse"](anchor) as endpoint:
            print(db.query("SHOW server_version", database="postgres"), flush=True)
            SAVE["seed_registry"](db)
            org, other_org = db.query("SELECT org_id FROM projects ORDER BY id").splitlines()
            db.query(f"""
                GRANT SELECT ON public.memberships, public.projects TO bind_api;
                INSERT INTO public.users (id) VALUES ('{USER}'), ('{PEER}');
                INSERT INTO public.memberships (org_id, user_id, role) VALUES ('{org}', '{USER}', 'viewer'), ('{org}', '{PEER}', 'viewer');
                INSERT INTO public.chat_threads (project_id, user_id, id, first_request_id)
                VALUES (1, '{USER}', '{THREAD}', gen_random_uuid()), (1, '{PEER}', '{PEER_THREAD}', gen_random_uuid());
            """)
            parser = EXECUTION["seed_parser"](db)
            assert EXECUTION["exclude"](db, org, 11) == "1"
            ch = SAVE["CHClient"](endpoint, user="default", password="")
            ch.execute("CREATE USER bind_chat IDENTIFIED WITH no_password DEFAULT ROLE bind_chat_role")
            ch.execute("CREATE USER bind_chat_long IDENTIFIED WITH no_password DEFAULT ROLE bind_chat_long_range_role")
            EXECUTION["seed_events"](ch, parser, cutoff)
            verify(executable, db, ch, org, other_org, cutoff)


if __name__ == "__main__":
    main()
