#!/usr/bin/env python3
"""Exercise candidate evidence as bind_worker against disposable production-schema stores."""

from contextlib import contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from threading import Condition, Thread
import time
from urllib.parse import parse_qsl, urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
SAVE = runpy.run_path(str(ROOT / "services/api/dashboard_save/tests/verify.py"))
EVENT = "evt_Sales"
PRICE = "fld_Price"
GROUP = "fld_Text"


def seed_parser(db):
    db.query("""
        INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
        VALUES (1, 'tpl_Execution', 'evt_Sales', 'active', '{"kind":"mined"}', '{"kind":"text"}');
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
        VALUES (1, 'tpl_Execution', 'evt_Sales', 1, '{"template":"tpl_Execution","version":1,
            "origin":"user","status":"active","match":{"kind":"text"},
            "fields":[{"id":"fld_Price","type":"int"},{"id":"fld_Text","type":"string"}],"tests":[]}'::jsonb);
        INSERT INTO registry_project_snapshots (project_id, bundle)
        SELECT 1, jsonb_build_object('specs', jsonb_build_array(coalesce(p.spec_source, p.spec::text)),
            'storage', jsonb_build_object('version', 1, 'parsers',
                jsonb_build_array(jsonb_build_object('template_id', p.template_id, 'parser_version', p.version,
                    'event_type_id', p.event_type_id, 'template_storage_id', t.storage_id::text,
                    'event_type_storage_id', e.storage_id::text, 'fields',
                    '[{"field_id":"fld_Price","type":"int","pii":"none","slot":"i01"},
                      {"field_id":"fld_Text","type":"string","pii":"none","slot":"s01"}]'::jsonb))))
        FROM registry_parser_specs p
        JOIN registry_templates t ON (t.project_id, t.id) = (p.project_id, p.template_id)
        JOIN registry_event_types e ON (e.project_id, e.id) = (p.project_id, p.event_type_id);
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT 1, 'tpl_Execution', 1, snapshot_version FROM registry_project_snapshots WHERE project_id = 1;
    """)
    return tuple(map(int, db.query("""
        SELECT e.storage_id, t.storage_id FROM registry_templates t
        JOIN registry_event_types e ON (e.project_id, e.id) = (t.project_id, t.event_type_id)
        WHERE t.project_id = 1 AND t.id = 'tpl_Execution'
    """).split("|")))


def exclude(db, org, record):
    return db.query(f"""
        SET LOCAL bind.org_id = '{org}';
        SET LOCAL bind.project_id = '1';
        SELECT deletion_append_request(1, '00000000-0000-0000-0000-{record:012d}',
            jsonb_build_object('kind', 'record_ids'),
            ARRAY[{record}]::public.event_rec_seq[]);
    """, "bind_worker")


def seed_events(ch, ids, cutoff):
    def row(seq, env, price, *, project=1, at=cutoff - 1_000_000, group="active"):
        seconds, ns = divmod(at, 10**9)
        stamp = datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        stamp = f"{stamp}.{ns // 1_000_000:03}"
        return dict(project_id=project, event_id=ids[0], template_id=ids[1], parser_version=1,
                    ts=stamp, ingest_ts=stamp, rec_seq=seq, env=env, i01=price, s01=group, retention_days=396)

    rows = [
        row(10, "healthy", 42),
        row(11, "healthy", 777),  # Excluded by the PostgreSQL deletion journal.
        row(12, "empty", 990, at=cutoff),
        row(13, "empty", 991, project=2),
        row(14, "zeros", 0),
        row(15, "cold", 43, at=cutoff - 61 * 86_400 * 10**9),
    ] + [row(100 + i, "groups", 1, group=f"group-{i}") for i in range(25)]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="save_seed")


def candidate(key, *, env="healthy", field=PRICE, groups=(), until=None):
    window = {"range": "7d"} if until is None else {"from_ns": str(until - 60 * 10**9), "until_ns": str(until)}
    return {"key": key, "query": {
        "kind": "series", "source": {"event": EVENT}, "time": window | {"interval": "1h"},
        "measures": [{"name": "amount", "agg": "sum", "field": field}],
        "filters": [{"field": "env", "op": "eq", "value": env}], "group_by": list(groups),
    }}


class ReaderWitness:
    def __init__(self, ch):
        self.ch = ch
        self.changed = Condition()
        self.started = 0
        self.released = 0
        self.closed = False
        self.responses = []

    def wait_for(self, count):
        with self.changed:
            assert self.changed.wait_for(lambda: self.started >= count, timeout=4), (
                self.started, count, self.responses,
            )
            assert self.started == count, (self.started, count)

    def assert_blocked(self, count):
        with self.changed:
            assert not self.changed.wait_for(lambda: self.started > count, timeout=0.25), self.started

    def release(self, count):
        with self.changed:
            self.released = count
            self.changed.notify_all()

    @contextmanager
    def serve(self):
        witness = self

        class Reader(BaseHTTPRequestHandler):
            def do_POST(self):
                sql = self.rfile.read(int(self.headers["Content-Length"])).decode()
                params = dict(parse_qsl(urlsplit(self.path).query))
                user = self.headers["X-ClickHouse-User"]
                with witness.changed:
                    witness.started += 1
                    number = witness.started
                    witness.changed.notify_all()
                    released = witness.changed.wait_for(
                        lambda: witness.released >= number or witness.closed, timeout=7,
                    )
                    if not released or witness.closed:
                        return
                code, body, _ = witness.ch.raw(sql, params=params, user=user, timeout=8)
                with witness.changed:
                    witness.responses.append((user, params, code, json.loads(body) if code == 200 else body))
                payload = body.encode()
                self.send_response(code)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, *_):
                pass

        class Server(ThreadingHTTPServer):
            daemon_threads = False

        with Server(("127.0.0.1", 0), Reader) as server:
            thread = Thread(target=server.serve_forever)
            thread.start()
            try:
                yield f"http://127.0.0.1:{server.server_port}"
            finally:
                with self.changed:
                    self.closed = True
                    self.changed.notify_all()
                server.shutdown()
                thread.join()


def verify(binary, work, db, ch, cutoff, org, other_org):
    def launch(endpoint, cases, **settings):
        path = work / "candidates.json"
        path.write_text(json.dumps(cases))
        return subprocess.Popen([binary], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={
            **os.environ, "EXECUTION_PG": db.url("bind_worker", "bind_test"), "EXECUTION_ORG": org,
            "EXECUTION_CUTOFF": str(cutoff), "EXECUTION_CLICKHOUSE": endpoint, "EXECUTION_CASES": str(path),
            **settings,
        })

    def finish(process):
        try:
            out, err = process.communicate(timeout=15)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
            raise
        assert process.returncode == 0, (out, err)
        return list(map(json.loads, out.splitlines()))

    cases = [
        candidate("healthy"),
        candidate("empty", env="empty"),
        candidate("zeros", env="zeros"),
        candidate("groups", env="groups", groups=(GROUP,)),
        candidate("invalid", field=GROUP),
        candidate("retired", field="fld_OldPrice"),
        candidate("foreign", field="fld_Private"),
        candidate("past-cutoff", until=cutoff + 1),
    ]
    witness = ReaderWitness(ch)
    witness.release(4)
    with witness.serve() as endpoint, launch(endpoint, cases) as process:
        result = finish(process)
    assert [(r["key"], r["query"]) for r in result] == [(c["key"], c["query"]) for c in cases], result
    assert all(row["primitive"] == "timeseries" for row in result), result
    assert [row["healthy"] for row in result] == [True] + [False] * 7, result
    assert result[0]["fields"] == [PRICE] and result[3]["group_fields"] == [GROUP], result
    assert [row["duration_ms"] is None for row in result] == [False] * 4 + [True] * 4, result
    warnings = ["no display data", "only zeros", "25 groups", "must be numeric",
                "is retired", "is unknown in this project", "past the run cutoff"]
    for row, warning in zip(result[1:], warnings, strict=True):
        assert any(warning in note for note in row["warnings"]), (row, warning)
    assert witness.started == 4 and len(witness.responses) == 4, witness.responses
    totals = []
    for user, params, code, body in witness.responses:
        assert (user, params["SQL_bind_project"], params["readonly"], code) == ("save_dash", "1", "1", 200)
        assert int(params["param_read_until"]) == cutoff // 1_000_000, params
        totals.append(sum(int(row["m0"]) for row in body["data"]))
    assert sorted(totals) == [0, 0, 25, 42], totals
    print("PASS real health, data and group checks, exact IR, cutoff, scoped retired/foreign references and deletion exclusion")

    all_healthy = [candidate(f"batch-{i}") for i in range(8)]
    witness = ReaderWitness(ch)
    with witness.serve() as endpoint:
        for requests, settings, reason in (
            (all_healthy + all_healthy[:1], {}, "at most eight"),
            (all_healthy[:1] * 2, {}, "unique candidate"),
            (all_healthy, {"EXECUTION_ORG": other_org}, "authority is unavailable"),
            (all_healthy, {"EXECUTION_REGISTRY_DELTA": "1"}, "authority changed"),
            (all_healthy, {"EXECUTION_DELETION_DELTA": "1"}, "authority changed"),
        ):
            with launch(endpoint, requests, **settings) as process:
                refused = finish(process)
            assert len(refused) == 1 and reason in refused[0]["error"], refused
        assert witness.started == 0
        missing = candidate("missing", field="fld_Absent")
        invalid_shape = candidate("invalid-shape")
        invalid_shape["query"]["project_id"] = 2
        with launch(endpoint, [missing, invalid_shape]) as process:
            rejected = finish(process)
        assert "fld_Absent is unknown" in rejected[0]["warnings"][0], rejected
        assert "project_id" in rejected[1]["warnings"][0], rejected
        assert all(row["healthy"] is False and row["duration_ms"] is None for row in rejected), rejected
        assert witness.started == 0
        with launch(endpoint, all_healthy) as process:
            try:
                witness.wait_for(4)
                witness.assert_blocked(4)
                witness.release(4)
                witness.wait_for(8)
                witness.release(8)
                result = finish(process)
            finally:
                if process.poll() is None:
                    process.kill()
        assert len(result) == 8 and all(row["healthy"] for row in result), result
        assert [row["key"] for row in result] == [row["key"] for row in all_healthy]
    print("PASS only four ClickHouse requests per wave, eight per attempt, stable evidence order and preflight fencing")

    cold = candidate("cold", env="cold")
    cold["query"]["time"] = {"range": "62d", "interval": "1d"}
    witness = ReaderWitness(ch)
    witness.release(1)
    with witness.serve() as endpoint, launch(endpoint, [cold]) as process:
        result = finish(process)
    assert len(result) == 1 and result[0]["healthy"], result
    assert any(user == "save_dash_long" and code == 200 for user, _, code, _ in witness.responses), witness.responses

    witness = ReaderWitness(ch)
    with witness.serve() as endpoint, launch(endpoint, [cold]) as process:
        try:
            witness.wait_for(1)
            out, err = process.communicate(timeout=6)
            assert process.returncode == 0, (out, err)
            timed_out, = map(json.loads, out.splitlines())
            assert timed_out["healthy"] is False and timed_out["duration_ms"] is None, timed_out
            assert "transport failed" in timed_out["warnings"][0], timed_out
            assert witness.responses == []
        finally:
            if process.poll() is None:
                process.kill()
    print("PASS cold reader routing and a held cold request rejected within the worker wave deadline")

    for action in (
        lambda: db.query("UPDATE registry_event_types SET description = 'new' WHERE project_id = 1 AND id = 'evt_Sales'"),
        lambda: exclude(db, org, 66),
    ):
        witness = ReaderWitness(ch)
        with witness.serve() as endpoint, launch(endpoint, all_healthy) as process:
            try:
                witness.wait_for(4)
                action()
                witness.release(8)
                result = finish(process)
            finally:
                if process.poll() is None:
                    process.kill()
        assert witness.started == 4 and result == [{"error": "candidate execution authority changed"}], result
    print("PASS real registry and deletion changes discard held evidence and stop the second wave")


def main():
    meshc = os.environ.get("MESHC") or ROOT / ".build/toolchain/bin/meshc"
    # Deliberately use a cutoff outside a dashboard cache boundary.
    cutoff = ((time.time_ns() - 120 * 10**9) // (3600 * 10**9) * 3600 + 19) * 10**9 + 137_000_000
    anchor = datetime.fromtimestamp(cutoff // 10**9, timezone.utc)
    with TemporaryDirectory(prefix="bind-dashboard-execution-") as directory:
        work = Path(directory)
        binary = work / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        with SAVE["POSTGRES"](work) as db, SAVE["clickhouse"](anchor) as endpoint:
            print(db.query("SELECT version()", database="postgres"), flush=True)
            SAVE["seed_registry"](db)
            org, other_org = db.query("SELECT org_id FROM projects ORDER BY id").splitlines()
            ids = seed_parser(db)
            assert exclude(db, org, 11) == "1"
            ch = SAVE["CHClient"](endpoint, user="default", password="")
            seed_events(ch, ids, cutoff)
            verify(binary, work, db, ch, cutoff, org, other_org)


if __name__ == "__main__":
    main()
