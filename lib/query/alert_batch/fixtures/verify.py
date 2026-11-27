#!/usr/bin/env python3
"""Exercise the Mesh alert reader against disposable PostgreSQL and pinned ClickHouse."""

from contextlib import contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import parse_qsl, urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "services/api/tests"))
from native_clickhouse import native_clickhouse
from verify_auth import HIDDEN_ORG
from verify_logs import (
    FOREIGN, LITERAL, PROJECT, RESTRICTED, U64_MAX, VISIBLE_ORG,
    append_deletion, clickhouse, database, provision, provision_logs_authority,
)


@contextmanager
def witness(ch):
    requests = []
    on_read = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            sql = self.rfile.read(int(self.headers["Content-Length"])).decode()
            params = dict(parse_qsl(urlsplit(self.path).query, keep_blank_values=True))
            user = self.headers["X-ClickHouse-User"]
            status, body, _ = ch.raw(sql, params=params, user=user, timeout=3)
            requests.append((sql, params, user, status, body))
            if on_read:
                on_read.pop()()
            self.send_response(status)
            self.end_headers()
            self.wfile.write(body.encode())

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", requests, on_read
        finally:
            server.shutdown()
            thread.join()


def seed(ch):
    assert ch.execute("SELECT version()") == "26.3.72.6"
    ch.execute("CREATE USER fixture_eval IDENTIFIED WITH no_password DEFAULT ROLE bind_alert_eval_role")
    ch.execute("CREATE USER fixture_storage_admin IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    ch.execute("CREATE USER fixture_dash IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    start = int(ch.execute("SELECT toUnixTimestamp(toStartOfMinute(now())) - 600"))

    def row(offset, env, service, severity, event, count, project=PROJECT):
        return dict(project_id=int(project), env=env, service=service, severity=severity, event_id=str(event),
                    record_count=str(count), minute=stamp(offset))

    def stamp(offset):
        return datetime.fromtimestamp(start + offset, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")

    rows = [
        row(-60, "production", "api", 17, 7, 99),
        row(0, "production", "api", 9, 7, 8),
        row(0, "production", "api", 17, U64_MAX, 2),
        row(0, "production", "worker", 24, 7, 3),
        row(0, "production", "api", 16, 0, 5),
        row(0, LITERAL, "api", 17, 7, 6),
        row(0, "wide", "api", 17, 7, 9007199254740995),
        row(0, "production", "api", 24, U64_MAX, 1000, FOREIGN),
        row(60, "production", "api", 9, 7, 4),
        row(120, "production", "api", 17, 7, 99),
    ] + [row(0, f"rank-{index:02}", "rank", 9, 7, 1) for index in range(53)]
    ch.execute("INSERT INTO bind.template_counts_1m FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)))
    actor_rows = [
        (PROJECT, U64_MAX, "production", 0, 2, "['a', 'b']"),
        (PROJECT, 8, "production", 60, 2, "['b', 'c']"),
        (PROJECT, U64_MAX, "staging", 60, 1, "['staging']"),
        (PROJECT, 0, "production", 0, 1, "['no-event']"),
        (PROJECT, 9, "production", 0, 0, "['no-events']"),
        (PROJECT, U64_MAX, "production", 120, 1, "['too-new']"),
        (FOREIGN, U64_MAX, "production", 0, 4, "['a', 'b', 'c', 'foreign']"),
    ]
    for project, event, env, offset, count, actors in actor_rows:
        ch.execute(f"""INSERT INTO bind.event_counts_1m
            SELECT toUInt32({project}), toUInt64({event}), '{env}', toDateTime('{stamp(offset)}', 'UTC'),
                   toUInt64({count}), uniqHLL12State(actor)
            FROM (SELECT arrayJoin({actors}) AS actor)""")
    return start * 10**9


def verify_role(ch):
    params = {"readonly": 1, "SQL_bind_project": PROJECT, "quota_key": PROJECT}
    query = """SELECT getSetting('readonly'), getSetting('max_execution_time'), getSetting('max_rows_to_read'),
        getSetting('max_result_rows'), getSetting('timeout_overflow_mode'), getSetting('read_overflow_mode')"""
    assert ch.execute(query, params=params, user="fixture_eval") == "1\t2\t50000000\t50\tthrow\tthrow"
    assert ch.execute(query, params=params, user="fixture_dash") == "1\t5\t500000000\t10000\tthrow\tthrow"
    for name, value in (("max_execution_time", "3"), ("max_rows_to_read", "50000001"),
                        ("read_overflow_mode", "break")):
        ch.expect_error("SELECT 1", params=params | {name: value}, user="fixture_eval",
                        contains=("SETTING_CONSTRAINT_VIOLATION", "READONLY"))
    for table in ("template_counts_1m", "event_counts_1m"):
        query = f"SELECT DISTINCT project_id FROM bind.{table}"
        assert ch.execute(query, params=params, user="fixture_eval") == PROJECT
        assert ch.execute(query, params=params | {"SQL_bind_project": FOREIGN}, user="fixture_eval") == FOREIGN
        assert ch.execute(query, params=params | {"SQL_bind_project": "0"}, user="fixture_eval") == ""
        for invalid in (None, "-1", "4294967296"):
            bad = {"readonly": 1} if invalid is None else params | {"SQL_bind_project": invalid}
            assert ch.raw(query, params=bad, user="fixture_eval")[0] != 200, (table, invalid)
    for table in ("events", "logs", "template_counts_1m"):
        sql = f"SELECT count() FROM bind.{table}" if table != "template_counts_1m" else f"TRUNCATE TABLE bind.{table}"
        ch.expect_error(sql, params=params | {"readonly": 0}, user="fixture_eval", contains="ACCESS_DENIED")
    ch.expect_error("SELECT sum(cityHash64(number)) FROM numbers(50100000) SETTINGS max_threads = 1",
                    params=params | {"readonly": 0}, user="fixture_eval", contains="TOO_MANY_ROWS")
    ch.expect_error("SELECT sum(sleepEachRow(0.01) + number) FROM numbers(300) "
                    "SETTINGS max_block_size = 25, max_threads = 1", params=params | {"readonly": 0}, user="fixture_eval",
                    contains="TIMEOUT_EXCEEDED")
    print("PASS profile locks 2 seconds and 50M rows, enforces both limits, scopes both tables and leaves dashboard limits intact")


def verify_reads(run, requests, on_read, revision, sql):
    expected = {
        "actors": "0:3", "actors_exact": "0:3", "actors_miss": "0:none", "errors": "0:2",
        "events": "0:17", "events_exact": "0:2", "events_zero_id": "0:none", "hostile": "0:6",
        "logs": "0:19", "miss": "0:none", "prior": "0:99", "short": "0:4", "wide_count": "0:9007199254740995",
        "zero_errors": "0:0", "zero_rate": "0:0.0", "empty_groups": "0:",
        "by_event": f"0:{U64_MAX}=2,0=0,7=0", "by_actor_event": f"0:8/production=2,{U64_MAX}/production=2",
        "top_50": "0:" + ",".join(f"rank-{index:02}=1" for index in range(50)),
    }
    got = run("batch", 8)
    assert not any(value.startswith("failed:") for value in got.values()), got
    assert math.isclose(float(got.pop("rate").split(":")[1]), 200 / 19, rel_tol=1e-5), got
    assert got == expected, got
    original = [request[:4] for request in requests]
    got = run("reverse", 8)
    got.pop("rate")
    assert got == expected and [request[:4] for request in requests[8:]] == original
    statements = [statement for statement, _, _, _ in original]
    assert sum("GROUP BY" in statement for statement in statements) == 4
    template_scalar, scalar_params, _, _ = next(request for request in original if " AS m10" in request[0])
    assert "sumIf(" in template_scalar and "GROUP BY" not in template_scalar
    assert LITERAL not in template_scalar and U64_MAX not in template_scalar
    assert LITERAL.encode().hex() in scalar_params.values() and U64_MAX in scalar_params.values()
    assert sum("FROM bind.event_counts_1m" in statement for statement in statements) == 2
    assert run("foreign", 2, project=FOREIGN, org=HIDDEN_ORG) == {"actors": "0:4", "logs": "0:1000"}
    assert run("event_unverified", 1) == {"events": "base:ScopedEvents:RollupUnverified", "logs": "0:19"}
    assert run("unpublished", 0) == {"logs": "base:ScopedLogs:RollupUnverified"}
    assert run("short_watermark", 0) == {"actors": "base:ScopedEvents:RollupUnverified"}
    assert run("binding_budget", 0) == {f"budget{index}": "base:ScopedLogs:BindingBudgetExceeded" for index in range(16)}
    assert run("fallbacks", 0) == {
        "actors_service": "base:ScopedEvents:UnsupportedRule", "actors_young": "base:ScopedEvents:ActorDelayTooShort",
        "bad_id": "base:ScopedEvents:UnsupportedRule", "events_release": "base:ScopedEvents:UnsupportedRule",
        "ir": "base:OriginalQuery:UnsupportedRule", "partial": "base:ScopedLogs:UnalignedWindow",
    }
    assert run("wrong_org", 0, org=HIDDEN_ORG) == {"logs": "hold:AuthorityUnavailable"}
    assert run("wrong_role", 1, user="fixture_dash", status_ok=False)["logs"].startswith("failed:")
    print("PASS batched scalars across tables and windows, independent top-50 breakdowns, exact bindings and results for both tenants")

    on_read.append(lambda: revision.write_text("rewritten"))
    assert run("revision_race", 1) == {"logs": "base:ScopedLogs:AuthorityChanged"}
    on_read.append(lambda: append_deletion(sql, 1, "record_ids", [U64_MAX]))
    assert run("journal_race", 1) == {"logs": "base:ScopedLogs:JournalExclusions"}
    assert run("journal", 0) == {
        "actors": "base:ScopedEvents:JournalExclusions", "events": "base:ScopedEvents:JournalExclusions",
        "logs": "base:ScopedLogs:JournalExclusions",
    }
    append_deletion(sql, 2, "actor", project=RESTRICTED, value_digest="1" * 64)
    assert run("pending", 0, project=RESTRICTED) == {"logs": "hold:AuthorityUnavailable"}
    append_deletion(sql, 3, "project")
    assert run("tombstone", 0) == {"logs": "hold:ProjectDeleted"}
    print("PASS coverage change and real journal append discard returned counts, exclusions skip both tables, pending and deleted projects hold")


def main():
    with TemporaryDirectory(prefix="bind-alert-rollup-batches-") as tmp:
        directory = Path(tmp)
        binary = directory / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", HERE / "mesh", "--output", binary], check=True)
        engine = native_clickhouse(directory) if os.environ.get("CLICKHOUSE_BIN") else clickhouse()
        with engine as ch, database(directory) as (url, sql), witness(ch) as (endpoint, requests, on_read):
            start = seed(ch)
            verify_role(ch)
            provision(sql)
            provision_logs_authority(sql)
            revision = directory / "coverage-revision"
            revision.write_text("published")
            literal = directory / "filter-literal"
            literal.write_text(LITERAL, encoding="utf-8")

            def run(mode, queries, *, project=PROJECT, org=VISIBLE_ORG, user="fixture_eval", status_ok=True):
                before = len(requests)
                env = os.environ | {
                    "FIXTURE_MODE": mode, "FIXTURE_CLICKHOUSE": endpoint, "FIXTURE_PROJECT": project,
                    "FIXTURE_ORG": org, "FIXTURE_USER": user, "FIXTURE_START": str(start),
                    "FIXTURE_POSTGRES": url.replace("//postgres@", "//bind_worker@"),
                    "FIXTURE_REVISION": str(revision), "FIXTURE_LITERAL_FILE": str(literal),
                }
                result = subprocess.check_output([binary], env=env, text=True, timeout=30)
                seen = requests[before:]
                assert len(seen) == queries and not on_read, (mode, result, seen)
                for _, params, account, status, body in seen:
                    assert (status == 200) == status_ok and account == user, (mode, status, body)
                    assert {params[key] for key in ("SQL_bind_project", "quota_key", "param_project")} == {project}
                    assert params["output_format_json_quote_64bit_integers"] == "1"
                    assert (params["readonly"], params["wait_end_of_query"], params["max_execution_time"],
                            params["max_rows_to_read"]) == ("1", "1", "2", "50000000"), params
                return dict(line.split("|", 1) for line in result.strip().splitlines())

            verify_reads(run, requests, on_read, revision, sql)
            for table in ("template_counts_1m", "event_counts_1m"):
                assert ch.execute(f"SELECT count() > 0 FROM bind.{table} WHERE project_id = {PROJECT}",
                                  user="fixture_storage_admin") == "1"
            print(f"PASS ClickHouse {ch.execute('SELECT version()')} and PostgreSQL {sql('-c', 'SHOW server_version')}")


if __name__ == "__main__":
    main()
