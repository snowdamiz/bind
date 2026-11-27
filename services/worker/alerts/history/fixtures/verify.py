#!/usr/bin/env python3
"""Replay one bounded query per rule on disposable PostgreSQL and ClickHouse."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "lib/query/alert_batch/fixtures"))
from verify import witness
from verify_auth import HIDDEN_ORG, VISIBLE_ORG, database, provision
from verify_logs import FOREIGN, LITERAL, PROJECT, U64_MAX, append_deletion, clickhouse, provision_logs_authority

SECOND = 10**9
MINUTE = 60 * SECOND
DAY = 1440 * MINUTE
COUNT = {"name": "total", "agg": "count"}
LOGS = {"kind": "scalar", "source": {"scope": "project"}, "measures": [COUNT]}
FILTER = {"field": "env", "op": "eq", "value": LITERAL}
BREAKDOWN = LOGS | {"kind": "breakdown", "group_by": ["service"]}
EVENTS = LOGS | {"source": {"event": "evt_Historical"}}
ERRORS = {"builtin": "error_count", "scope": {"env": "rollup"}}
SCOPED_LOGS = LOGS | {"filters": [FILTER]}


def stamp(ns, precision=9):
    whole, fraction = divmod(ns, SECOND)
    time = datetime.fromtimestamp(whole, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    return time + ("." + f"{fraction:09}"[:precision] if precision else "")


def insert(ch, table, rows):
    ch.execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)),
               user="history_seed")


def seed(ch, sql):
    assert ch.execute("SELECT version()") == "26.3.72.6"
    ch.execute("CREATE USER history_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    ch.execute("CREATE USER history_base IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER history_rollup IDENTIFIED WITH no_password DEFAULT ROLE bind_alert_eval_role")
    sql("-c", f"""INSERT INTO public.registry_event_types (project_id, id, name, storage_id)
        OVERRIDING SYSTEM VALUE VALUES ({PROJECT}, 'evt_Historical', 'Historical', 19)""")
    horizon = int(ch.execute("SELECT toUnixTimestamp(toStartOfMinute(now()))")) * SECOND - MINUTE
    first = horizon - 14 * DAY + MINUTE
    logs = [
        (first - 90 * SECOND - 1, 9, "api"),
        (first - 90 * SECOND, 9, "api"),
        (first - 7 * DAY - 90 * SECOND, 17, "worker"),
        (first - 90 * SECOND - 1 - 7 * DAY, 17, "api"),
        (horizon - DAY - 90 * SECOND, 17, "worker"),
        (horizon - 90 * SECOND - 1, 17, "api"),
        (horizon - 90 * SECOND, 9, "api"),
        (horizon - MINUTE, 17, "worker"),
        (horizon - 1, 17, "api"),
        (horizon, 17, "api"),
    ]
    records = [dict(project_id=int(PROJECT), ts=stamp(at), rec_seq=str(seq), env=LITERAL,
                    service=service, severity=severity, retention_days=90)
               for seq, (at, severity, service) in enumerate(logs, 10)]
    records += [dict(records[-2], project_id=int(FOREIGN), rec_seq="990", severity=24),
                dict(records[-2], rec_seq=U64_MAX, severity=24),
                dict(records[-2], env="ignored", rec_seq="992")]
    records += [dict(records[-2], env="many", service=f"g{n}", rec_seq=str(1000+n)) for n in range(51)]
    insert(ch, "logs", records)
    event_records = [
        dict(project_id=project, event_id=str(event), template_id="2", parser_version=1, gen=gen,
             rec_seq=seq, ts=stamp(at, 3), ingest_ts=stamp(at, 3), retention_days=90)
        for at, project, event, gen, seq in [
            (horizon - 90 * SECOND, int(PROJECT), 19, 0, "40"),
            (horizon - 1_000_000, int(PROJECT), 19, 0, "41"),
            (horizon - 1_000_000, int(PROJECT), 19, 3, "42"),
            (horizon - 1_000_000, int(PROJECT), 18, 0, "43"),
            (horizon - 1_000_000, int(FOREIGN), 19, 0, "44"),
            (horizon - 1_000_000, int(PROJECT), 19, 0, U64_MAX),
            (horizon, int(PROJECT), 19, 0, "45"),
        ]
    ]
    insert(ch, "events", event_records)
    rollups = [(horizon - 3 * MINUTE, 3, 0), (horizon - MINUTE, 2, 19), (horizon, 70, 19)]
    insert(ch, "template_counts_1m", [
        dict(project_id=int(PROJECT), minute=stamp(at, 0), env="rollup", service="api",
             severity=9 if event == 0 else 17, record_count=str(count), event_id=str(event))
        for at, count, event in rollups
    ] + [dict(project_id=int(FOREIGN), minute=stamp(horizon - MINUTE, 0), env="rollup",
              service="api", severity=17, record_count="1000", event_id="19")])
    for at, event, actors in ((horizon - 2 * MINUTE, 19, "['a', 'b']"),
                              (horizon - MINUTE, 20, "['b', 'c']"),
                              (horizon - MINUTE, 0, "['ghost']")):
        ch.execute(f"""INSERT INTO bind.event_counts_1m
            SELECT toUInt32({PROJECT}), toUInt64({event}), 'rollup', toDateTime('{stamp(at, 0)}', 'UTC'),
                   count(), uniqHLL12State(actor) FROM (SELECT arrayJoin({actors}) AS actor)""", user="history_seed")
    return horizon, logs


def rule(query, *, window="90s", every="1m", offset=None, delay="60s", measure=None):
    selected = measure or query.get("builtin", "total")
    condition = {"measure": selected}
    spec = dict(spec_version=1, type="threshold", query=query, window=window, every=every,
                delay=delay, no_data="ok", resolve_after="0s", condition=condition)
    spec["for"] = "0s"
    if offset is None:
        condition.update(op="gt", value=1, resolve_value=0)
    else:
        spec.update(type="change", offset=offset, direction="up", pct=50, min_delta=0)
    return spec


def duration(value):
    return int(value[:-1]) * {"s": SECOND, "m": MINUTE, "h": 60 * MINUTE, "d": DAY}[value[-1]]


def expected(logs, first, horizon, width, cadence, shift=None, measure=len):
    def value_at(at):
        values = [severity for ts, severity, _ in logs if at - width <= ts < at]
        return measure(values) if values else None

    result = []
    for at in range(first, horizon + 1, cadence):
        value = value_at(at)
        prior = value_at(at - shift) if shift is not None else None
        if (value, prior) != (None, None):
            result.append((at, value, prior))
    return result


def decode(lines):
    assert lines[0].startswith("ok|"), lines
    _, epoch, usable = lines[0].split("|")
    groups = {}
    for line in lines[1:]:
        tag, *fields = line.split("|")
        if tag == "key":
            key, = fields
            assert key not in groups
            groups[key] = []
        else:
            at, current, previous = fields
            groups[key].append((int(at), json.loads(current), json.loads(previous)))
    return int(epoch), int(usable), groups


class ResponseControl:
    def __init__(self, client):
        self.client = client
        self.mode = None

    def raw(self, *args, **kwargs):
        status, body, headers = self.client.raw(*args, **kwargs)
        if self.mode == "truncated":
            body = body[: len(body) // 2]
        if self.mode == "oversize":
            body += " " * 8_388_609
        return status, body, headers


def verify(binary, directory, ch, sql, url):
    provision(sql)
    provision_logs_authority(sql)
    horizon, logs = seed(ch, sql)
    revision = directory / "revision"
    revision.write_text("one")
    controlled = ResponseControl(ch)
    with witness(controlled) as (endpoint, requests, on_read):
        def run(spec, *, requested=1, source="logs", project=PROJECT, org=VISIBLE_ORG, **override):
            before = len(requests)
            cadence, width, delay = (duration(spec[key]) for key in ("every", "window", "delay"))
            comparison = spec.get("offset")
            shift = width if comparison == "window" else duration(comparison) if comparison else 0
            last = int(override.pop("last", horizon))
            from_ns = last - 14 * DAY + cadence - width - shift
            reader = "history_rollup" if "builtin" in spec["query"] else "history_base"
            env = dict(
                PROJECT=project, ORG=org, RULE=json.dumps(spec), SOURCE=source,
                USER=reader, CLICKHOUSE=endpoint, AS_OF=str(horizon + delay + 123),
                WATERMARK=str(horizon + delay + 123), FROM=str(from_ns), UNTIL=str(last),
                RETAINED_FROM=str(from_ns), COMPLETE_UNTIL=str(last), SETTLED=str(last + 3 * MINUTE),
                REVISION=str(revision), POSTGRES=url.replace("//postgres@", "//bind_worker@"),
                SHAPE="breakdown" if spec["query"].get("group_by") else "scalar",
            ) | {key: str(value) for key, value in override.items()}
            result = subprocess.run([binary], text=True, timeout=15, capture_output=True,
                                    env=os.environ | {"FIXTURE_" + k: v for k, v in env.items()})
            assert result.returncode == 0, (spec, result.stdout, result.stderr)
            seen = requests[before:]
            assert len(seen) == requested and not on_read, (result.stdout, len(seen), requested)
            for statement, params, login, status, body in seen:
                assert login == reader and params["SQL_bind_project"] == params["quota_key"] == project
                assert params["readonly"] == params["wait_end_of_query"] == "1"
                assert "project_id =" in statement and LITERAL not in statement
                if status != 200:
                    print(f"ClickHouse HTTP {status}: {body}", file=sys.stderr)
            return result.stdout.strip().splitlines()

        first = horizon - 14 * DAY + MINUTE
        raw = logs + [(horizon - 1, 24, "api")]
        for offset, shift in ((None, None), ("window", 90 * SECOND), ("1d", DAY), ("7d", 7 * DAY)):
            series = expected(raw, first, horizon, 90 * SECOND, MINUTE, shift)
            usable = sum(c is not None and (shift is None or p is not None) for _, c, p in series)
            assert decode(run(rule(SCOPED_LOGS, offset=offset))) == (0, usable, {"": series})
            assert LITERAL.encode().hex() in requests[-1][1].values()
        sparse = expected(raw, horizon - 14 * DAY + 5 * MINUTE, horizon, 30 * SECOND, 5 * MINUTE)
        assert decode(run(rule(SCOPED_LOGS, window="30s", every="5m")))[2] == {"": sparse}
        earlier = horizon - MINUTE
        clipped = expected(raw, first - MINUTE, earlier, 90 * SECOND, MINUTE)
        assert decode(run(rule(SCOPED_LOGS), last=earlier, WATERMARK=horizon - 1))[2] == {"": clipped}
        print("PASS complete exact time grids including overlapping and gapped windows, all offsets, and watermark clamp")

        derived = LOGS | {"filters": [FILTER], "measures": [
            COUNT, {"name": "qualified", "agg": "count", "where": [
                {"field": "severity", "op": "gte", "value": 17}
            ]}, {"name": "fraction", "formula": "qualified / total"}
        ]}
        def fraction(values):
            return sum(value >= 17 for value in values) / len(values)

        series = expected(raw, first, horizon, 90 * SECOND, MINUTE, measure=fraction)
        assert decode(run(rule(derived, measure="fraction")))[2] == {"": series}
        assert series[0][1] == 0
        assert decode(run(rule(SCOPED_LOGS | {"filters": [FILTER | {"value": "absent"}]}))) == (0, 0, {})
        grouped = BREAKDOWN | {"filters": [FILTER], "measures": derived["measures"]}
        result = decode(run(rule(grouped, measure="fraction")))[2]
        assert result == {
            json.dumps([service.encode().hex().upper()]): expected(
                [row for row in raw if row[2] == service], first, horizon, 90 * SECOND, MINUTE, measure=fraction
            )
            for service in ("api", "worker")
        }, result
        assert decode(run(rule(EVENTS), source="evt_Historical"))[2][""][-1] == (horizon, 3, None)
        assert run(rule(LOGS | {"sql": "SELECT 1"}), requested=0)[0].startswith("query-refused")
        assert run(rule(LOGS | {"source": {"scope": "project", "project_id": FOREIGN}}), requested=0)[0].startswith("query-refused")
        assert run(rule(SCOPED_LOGS), requested=0, org=HIDDEN_ORG) == ["authority-unavailable"]
        assert run(rule(EVENTS | {"source": {"event": "evt_Unknown"}}),
                   source="evt_Unknown", requested=0)[0].startswith("query-refused")
        foreign = decode(run(rule(SCOPED_LOGS), project=FOREIGN, org=HIDDEN_ORG))
        assert foreign == (0, 1, {"": [(horizon, 1, None)]}), foreign
        print("PASS typed scalar and breakdown formulas, event visibility, missing versus zero, and tenant canaries")

        err_rule = rule(ERRORS, window="2m")
        assert decode(run(err_rule, source="template-counts"))[2] == {
            "": [(horizon - 2 * MINUTE, 0, None), (horizon - MINUTE, 0, None), (horizon, 2, None)]}
        actor_rule = rule({"builtin": "active_actors", "scope": {"env": "rollup"}},
                          window="2m", delay="5m")
        assert decode(run(actor_rule, source="event-actors"))[2][""][-1] == (horizon, 3, None)
        assert run(actor_rule, source="event-actors", requested=0, SETTLED=horizon + 3 * MINUTE - 1) == ["unverified-history"]
        rate = ERRORS | {"builtin": "error_rate", "group_by": ["env", "service"]}
        assert decode(run(rule(rate, window="2m", offset="window"), source="template-counts"))[2] == {
            '["726F6C6C7570","617069"]': [
                (horizon - 2 * MINUTE, 0, None), (horizon - MINUTE, 0, None), (horizon, 100, 0)
            ]}
        event_rule = rule(ERRORS | {"builtin": "event_count"}, window="2m")
        assert run(event_rule, source="template-counts", requested=0, EVENT_CURRENT="no") == ["unverified-history"]
        assert decode(run(event_rule, source="template-counts"))[2] == {"": [(horizon, 2, None)]}
        assert run(rule(SCOPED_LOGS), requested=0, WATERMARK="") == ["missing-watermark"]
        assert run(rule(SCOPED_LOGS), requested=0, WATERMARK=horizon - 5 * MINUTE) == ["stale-watermark"]
        assert run(rule(SCOPED_LOGS), requested=0, RETAINED_FROM=first - 90 * SECOND + 1) == ["unverified-history"]
        assert run(rule(SCOPED_LOGS), requested=0, COMPLETE_UNTIL=horizon - 1) == ["unverified-history"]
        assert run(rule(SCOPED_LOGS), requested=0, REVISION=directory / "missing") == ["unverified-history"]
        on_read.append(lambda: revision.write_text("two"))
        assert run(err_rule, source="template-counts") == ["authority-changed"]
        print("PASS exact rollup zero/empty, actor merge and lag, event classification, incomplete retention and revision fence")

        many = BREAKDOWN | {"filters": [FILTER | {"value": "many"}]}
        assert run(rule(many)) == ["too-many-instances"]
        assert run(rule(BREAKDOWN | {"filters": [FILTER], "limit": 1})) == ["too-many-instances"]
        for mode in ("truncated", "oversize"):
            controlled.mode = mode
            assert run(rule(SCOPED_LOGS))[0].startswith("read-failed")
        controlled.mode = None
        on_read.append(lambda: append_deletion(sql, 1, "record_ids", [U64_MAX]))
        assert run(rule(SCOPED_LOGS)) == ["authority-changed"]
        latest = decode(run(rule(SCOPED_LOGS)))
        assert latest[0] > 0 and latest[2] == {"": expected(logs, first, horizon, 90 * SECOND, MINUTE)}, latest
        assert decode(run(rule(EVENTS), source="evt_Historical"))[2][""][-1] == (horizon, 2, None)
        assert run(err_rule, requested=0, source="template-counts") == ["unverified-history"]
        append_deletion(sql, 2, "actor", value_digest="1" * 64)
        assert run(rule(SCOPED_LOGS), requested=0) == ["authority-unavailable"]
        append_deletion(sql, 3, "project")
        assert run(rule(SCOPED_LOGS), requested=0) == ["project-deleted"]
        print("PASS group and response overflow refusal, committed delete in flight, UInt64 exclusions, pending and tombstone")
        print(f"PASS ClickHouse {ch.execute('SELECT version()')} and PostgreSQL {sql('-c', 'SHOW server_version')}")


def main():
    with TemporaryDirectory(prefix="bind-historical-metric-") as temporary:
        directory = Path(temporary)
        binary = directory / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", HERE / "mesh", "--output", binary], check=True)
        with clickhouse() as ch, database(directory) as (url, sql):
            verify(binary, directory, ch, sql, url)


if __name__ == "__main__":
    main()
