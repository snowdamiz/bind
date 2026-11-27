#!/usr/bin/env python3
"""Run the native Registry routes against disposable PG/ClickHouse and the real web DTO."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
from tempfile import TemporaryDirectory

from verify_auth import HIDDEN_ORG, ROOT, USER_ID, VISIBLE_ORG, call, cors, digest, status
from verify_logs import EMPTY, FOREIGN, PROJECT, RESTRICTED, U64_MAX, append_deletion, login, logs_api

PAID = "tpl_fxOrderPaid"
DORMANT = "tpl_fxProviderTimeout"
BODYLESS = "tpl_fxRefundIssued"
ARGS = "tpl_RealArgs"
OBJECT = "tpl_RealObject"
FOREIGN_ONLY = "tpl_ForeignOnly"
MISSING_PROJECT = "4294967294"
FOREIGN_USER = "20000000-0000-0000-0000-000000000002"
PAID_STORAGE_ID = 2**63 - 1
SEED_USER = "registry_seed"


def literal(value):
    return "'" + value.replace("'", "''") + "'"


def pg_json(value):
    return literal(json.dumps(value, ensure_ascii=False)) + "::jsonb"


def seed_reader(ch, password):
    ch.execute(f"CREATE USER bind_dash IDENTIFIED WITH sha256_password BY '{password}' "
               "DEFAULT ROLE bind_dash_role SETTINGS log_query_settings = 1")
    ch.execute(f"CREATE USER {SEED_USER} IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")


def seed_catalog(sql, fixture):
    sql("-c", f"""
        INSERT INTO users (id) VALUES ('{FOREIGN_USER}');
        INSERT INTO memberships (org_id, user_id, role) VALUES ('{HIDDEN_ORG}', '{FOREIGN_USER}', 'viewer');
    """)
    token = secrets.token_hex(32)
    sql("-c", f"INSERT INTO sessions (token_hash, user_id) VALUES (decode('{digest(token)}', 'hex'), '{FOREIGN_USER}')")

    def template(project, id_, storage_id, state, event, source, pattern):
        if event:
            sql("-c", f"INSERT INTO registry_event_types (project_id, id, name) VALUES "
                f"({project}, {literal(event['id'])}, {literal(event['name'])}) ON CONFLICT DO NOTHING")
        event_id = literal(event["id"]) if event else "NULL"
        sql("-c", f"""
            INSERT INTO registry_templates (project_id, id, storage_id, status, event_type_id, source, match_pattern)
            OVERRIDING SYSTEM VALUE VALUES
            ({project}, {literal(id_)}, {storage_id}, {literal(state)}, {event_id}, {pg_json(source)}, {pg_json(pattern)})
        """)

    for id_, storage_id in ((PAID, PAID_STORAGE_ID), (DORMANT, 11), (BODYLESS, 14)):
        entry = fixture[id_]["template"]
        segments = [{key: value for key, value in part.items() if key != "class" or value != "word"}
                    for part in entry["skeleton"]]
        template(PROJECT, id_, storage_id, entry["status"], entry["event_type"],
                 entry["source"] | {"repo": "github.example/test", "symbol": "repo-only-canary"},
                 {"kind": "text", "segments": segments})
    template(PROJECT, ARGS, 12, "provisional", {"id": "evt_Args", "name": "args.observed"},
             {"kind": "sdk_template", "path": "repo-only-canary"}, {"kind": "args", "strings": ["", " / ", ""]})
    template(PROJECT, OBJECT, 13, "retired", {"id": "evt_Object", "name": "object.observed"},
             {"kind": "mined"}, {"kind": "object", "shape": ["message", "context.id"],
                                 "message": {"path": "message", "segments": [{"lit": "ready "}, {"hole": "count", "class": "int"}]}})
    for id_, storage_id in ((PAID, 21), (FOREIGN_ONLY, 22)):
        template(FOREIGN, id_, storage_id, "active", fixture[PAID]["template"]["event_type"] | {"name": "foreign.event"},
                 {"kind": "mined"}, {"kind": "text", "segments": [{"lit": "foreign catalog canary"}]})
    assert sql("-c", "SET ROLE bind_api; SELECT count(*) FROM registry_templates") == "0"
    assert sql("-c", f"SET ROLE bind_api; SET bind.project_id = '{PROJECT}'; "
               "SELECT count(*) FROM registry_templates") == "5"
    return f"__Host-bind_session={token}"


def timestamp(instant):
    return instant.removesuffix("Z").replace("T", " ")


def seed_logs(ch, fixture):
    paid = fixture[PAID]["template"]
    bodyless = fixture[BODYLESS]["template"]
    columns = "project_id, template_id, ts, rec_seq, body, retention_days"
    first = timestamp(paid["first_seen_at"])
    last = timestamp(paid["last_seen_at"])
    old_count = int(paid["record_count"]) - len(paid["samples"])
    ch.execute("SYSTEM STOP TTL MERGES bind.logs")
    ch.execute(f"""
        INSERT INTO bind.logs ({columns})
        SELECT {PROJECT}, toUInt64('{PAID_STORAGE_ID}'), toDateTime64('{first}', 9, 'UTC'),
               number, 'older log', 3650 FROM numbers({old_count})
    """, user=SEED_USER)
    active_new = timestamp(datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"))

    def row(project, id_, ts, seq, body, src=0):
        return dict(project_id=int(project), template_id=str(id_), ts=ts, rec_seq=str(seq), body=body,
                    src=src, retention_days=3650)

    rows = [
        row(PROJECT, PAID_STORAGE_ID, last, int(U64_MAX) - index, sample)
        for index, sample in enumerate(paid["samples"])
    ] + [
        row(PROJECT, PAID_STORAGE_ID, last, 999999, "canary deleted after the rollup write"),
        row(PROJECT, 12, active_new, 2, "worker <email:0123456789abcdef> <secret:jwt>"),
        row(PROJECT, 13, active_new, 3, "x" * 4095 + "☃" + "discarded suffix"),
        row(PROJECT, 0, active_new, 4, "unmatched log canary"),
        row(PROJECT, 14, timestamp(bodyless["first_seen_at"]), 7, "", src=2),
        row(PROJECT, 14, timestamp(bodyless["last_seen_at"]), 8, ""),
        row(FOREIGN, 21, active_new, 2, "foreign sample canary"),
        row(FOREIGN, PAID_STORAGE_ID, active_new, 3, "foreign project with same storage ID canary"),
        row(PROJECT, 22, active_new, 5, "foreign storage ID in authorized project"),
    ]
    ch.execute("INSERT INTO bind.logs FORMAT JSONEachRow\n" +
               "\n".join(json.dumps(value, ensure_ascii=False) for value in rows), user=SEED_USER)
    ch.execute(f"""
        INSERT INTO bind.logs ({columns})
        SELECT {PROJECT}, 11, now() - INTERVAL 2 DAY, 6, 'expired sample canary', 1
    """, user=SEED_USER)
    ch.execute(f"""
        DELETE FROM bind.logs WHERE project_id = {PROJECT} AND rec_seq = 999999
        SETTINGS lightweight_deletes_sync = 2
    """, user=SEED_USER)
    assert ch.execute(f"SELECT sum(record_count) FROM bind.template_counts_1m WHERE project_id = {PROJECT} "
                      f"AND template_id = {PAID_STORAGE_ID}", user=SEED_USER) == str(int(paid["record_count"]) + 1)
    assert ch.execute(f"SELECT count() FROM bind.logs WHERE project_id = {PROJECT} AND template_id = 11",
                      user=SEED_USER) == "1"


def verify(port, mail, sql, ch, fixture):
    foreign_cookie = seed_catalog(sql, fixture)
    seed_logs(ch, fixture)
    cookie, _ = login(port, mail)

    def get(project=PROJECT, template=None, **kwargs):
        path = f"/v1/projects/{project}/registry/templates" + (f"/{template}" if template is not None else "")
        return call(port, "GET", path, **({"cookie": cookie} | kwargs))

    status(get(cookie=None), 401, "unauthenticated")
    status(get(cookie=f"{cookie}; {cookie}"), 401, "unauthenticated")
    status(get(origin="https://foreign.example"), 403, "origin_mismatch")
    unavailable = status(get(MISSING_PROJECT, PAID), 404, "project_not_found")[1]
    for project in (FOREIGN, RESTRICTED, MISSING_PROJECT, "4294967296", "04294967290"):
        assert status(get(project, PAID), 404, "project_not_found")[1] == unavailable
        assert status(get(project, "tpl_NoSuch"), 404, "project_not_found")[1] == unavailable
        status(get(project), 404, "project_not_found")
    missing = status(get(template="tpl_missing"), 404, "template_not_found")[1]
    for id_ in (FOREIGN_ONLY, "not-a-template", "tpl_test%27%20OR%201%3D1"):
        assert status(get(template=id_), 404, "template_not_found")[1] == missing
    assert status(get(EMPTY), 200)[1] == {"templates": []}

    query_log = "FROM system.query_log WHERE initial_user = 'bind_dash' AND query_kind = 'Select'"
    ch.execute("SYSTEM FLUSH LOGS")
    assert ch.execute("SELECT count() " + query_log) == "0"
    print("PASS rejected requests and empty catalog issue zero ClickHouse SELECTs")

    headers, listing = status(get(), 200)
    cors(headers)
    assert len(listing["templates"]) == 5
    details = {}
    for row in listing["templates"]:
        assert "samples" not in row and "storage_id" not in row
        id_ = row["id"]
        params = f"?SQL_bind_project={FOREIGN}&param_templates=[21]&readonly=0"
        _, detail = status(get(template=id_ + params), 200)
        assert {key: value for key, value in detail["template"].items() if key != "samples"} == row
        details[id_] = detail
    paid = details[PAID]["template"]
    assert paid["samples"] == fixture[PAID]["template"]["samples"] and paid["record_count"] == "48210", paid
    assert paid["first_seen_at"] == "2026-11-20T09:14:03.120000000Z"
    assert paid["last_seen_at"] == "2026-11-26T11:58:12.004000000Z"
    assert details[DORMANT] == fixture[DORMANT]
    assert details[BODYLESS]["template"]["record_count"] == "2" and details[BODYLESS]["template"]["samples"] == []
    args = details[ARGS]["template"]
    assert args["samples"] == ["worker <email:0123456789abcdef> <secret:jwt>"]
    assert args["skeleton"] == [{"hole": "arg_1", "class": "json"}, {"lit": " / "}, {"hole": "arg_2", "class": "json"}]
    obj = details[OBJECT]["template"]
    assert obj["samples"] == ["x" * 4095 + "\ufffd"]
    assert {"hole": "count", "class": "int"} in obj["skeleton"] and obj["status"] == "retired"
    assert "repo-only-canary" not in json.dumps(details)

    _, foreign = status(get(FOREIGN, PAID, cookie=foreign_cookie), 200)
    assert foreign["template"]["event_type"]["name"] == "foreign.event"
    assert foreign["template"]["samples"] == ["foreign sample canary"]
    assert status(get(PROJECT, PAID, cookie=foreign_cookie), 404, "project_not_found")[1] == unavailable
    print("PASS exact retained count and nanosecond bounds, stale rollup, expired records, ordered scrubbed samples and two tenants")

    sql("-c", f"""
        INSERT INTO registry_templates (project_id, id, storage_id, source, match_pattern)
        OVERRIDING SYSTEM VALUE
        SELECT {EMPTY}, 'tpl_Wide' || n, 9000000000000000000 + n, '{{"kind":"mined"}}',
               '{{"kind":"text","segments":[{{"lit":"wide catalog"}}]}}'
        FROM generate_series(1, 1000) n
    """)
    _, bounded_catalog = status(get(EMPTY), 200)
    assert len(bounded_catalog["templates"]) == 1000
    ch.execute(f"""
        INSERT INTO bind.logs (project_id, template_id, ts, rec_seq, body, retention_days)
        SELECT {EMPTY}, toUInt64('9000000000000000001'), now(), number, repeat('x', 4096), 1
        FROM numbers(20000)
    """, user=SEED_USER)
    status(get(EMPTY, "tpl_Wide1"), 503, "registry_unavailable")
    sql("-c", f"""
        INSERT INTO registry_templates (project_id, id, source, match_pattern) VALUES
        ({EMPTY}, 'tpl_OverLimit', '{{"kind":"mined"}}', '{{"kind":"text","segments":[{{"lit":"extra"}}]}}')
    """)
    status(get(EMPTY), 503, "registry_unavailable")
    assert status(get(EMPTY, "tpl_OverLimit"), 200)[1]["template"]["record_count"] == "0"
    print("PASS catalog and ClickHouse read budgets fail with an error instead of partial data")

    assert append_deletion(sql, 1, "record_ids", [U64_MAX]) == "1"
    _, after = status(get(template=PAID), 200)
    assert after["template"]["record_count"] == "48209", after
    assert paid["samples"][0] not in after["template"]["samples"], after
    assert ch.execute(f"SELECT count() FROM bind.logs WHERE project_id = {PROJECT} AND rec_seq = {U64_MAX}",
                      user=SEED_USER) == "1"
    print("PASS journal removes an exact UInt64 row from registry counts and samples while it remains on disk")

    ch.execute("SYSTEM FLUSH LOGS")
    reads = ch.execute("SELECT count() " + query_log)
    assert ch.execute("SELECT DISTINCT Settings['readonly'], Settings['max_bytes_to_read'] "
                      + query_log + " AND type = 'QueryFinish'") == "1\t67108864"
    membership = f"WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'"
    sql("-c", "DELETE FROM memberships " + membership)
    status(get(), 404, "project_not_found")
    status(get(template=PAID), 404, "project_not_found")
    sql("-c", f"DELETE FROM sessions WHERE user_id = '{FOREIGN_USER}'")
    status(get(FOREIGN, PAID, cookie=foreign_cookie), 401, "unauthenticated")
    ch.execute("SYSTEM FLUSH LOGS")
    assert ch.execute("SELECT count() " + query_log) == reads
    print("PASS revocation blocks both registry reads before ClickHouse")
    return {"list": listing, "details": details, "missing": missing}


def main():
    runner = Path(__file__).with_name("verify_registry_contract.mjs")
    with TemporaryDirectory(prefix="bind-registry-contract-") as tmp:
        work = Path(tmp)
        shutil.copytree(ROOT / "web/src/api", work / "src/api")
        (work / "fixture").mkdir()
        shutil.copy2(ROOT / "web/fixture/registry.ts", work / "fixture/registry.ts")
        modules = Path(os.environ.get("BIND_REGISTRY_WEB_NODE_MODULES", ROOT / "web/node_modules")).resolve(strict=True)
        (work / "node_modules").symlink_to(modules, target_is_directory=True)
        node = [os.environ.get("NODE", "node"), runner, work]
        fixture = json.loads(subprocess.check_output(node, text=True))
        with logs_api(seed_clickhouse=seed_reader) as (port, _, mail, sql, ch, _):
            payload = verify(port, mail, sql, ch, fixture)
        path = work / "native.json"
        path.write_text(json.dumps(payload))
        subprocess.run([*node, path], check=True)


if __name__ == "__main__":
    main()
