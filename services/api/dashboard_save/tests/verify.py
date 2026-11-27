#!/usr/bin/env python3
"""Exercise the compiled save boundary with T5.1.1, T5.4.1, and scoped series SQL."""

import argparse
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
from tempfile import TemporaryDirectory
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
STORAGE = ROOT / "evals/storage"
sys.dont_write_bytecode = True
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient

MIGRATIONS = runpy.run_path(str(ROOT / "scripts/migrate"))
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]


def seed_registry(db):
    roles = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=roles.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    db.query("CREATE ROLE bind_load_dispatcher LOGIN NOBYPASSRLS", database="postgres")
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    pairs = MIGRATIONS["postgres_pairs"]()
    url = db.url("bind_migrator", "bind_test")
    dashboard = "20261127001205_dashboard_revisions.up.sql"
    MIGRATIONS["migrate_postgres"](url, [pair for pair in pairs if pair[0].filename < dashboard])
    db.query("""
        INSERT INTO public.organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO public.projects (org_id, slug, name)
        SELECT id, slug, name FROM public.organizations ORDER BY slug;
    """)
    MIGRATIONS["migrate_postgres"](url, pairs)
    db.query("""
        INSERT INTO public.registry_event_types (project_id, id, name)
        VALUES (1, 'evt_Sales', 'Sales'), (2, 'evt_Sales', 'Other sales'), (1, 'evt_Trial', 'Trial');
        INSERT INTO public.registry_entities (project_id, id, name)
        VALUES (1, 'ent_PersonA', 'Buyer'), (1, 'ent_PersonB', 'Prospect'), (1, 'ent_Org', 'Customer');
        INSERT INTO public.registry_fields
            (project_id, id, event_type_id, name, field_type, slot, retired_at)
        VALUES (1, 'fld_Price', 'evt_Sales', 'price', 'int', 'i01', NULL),
               (1, 'fld_OldPrice', 'evt_Sales', 'old_price', 'int', 'i02', now()),
               (1, 'fld_Text', 'evt_Sales', 'text', 'string', 's01', NULL),
               (1, 'fld_Ratio', 'evt_Sales', 'ratio', 'float', 'f01', NULL),
               (1, 'fld_Flag', 'evt_Sales', 'flag', 'bool', 'b01', NULL),
               (2, 'fld_OldPrice', 'evt_Sales', 'price', 'int', 'i01', NULL),
               (2, 'fld_Private', 'evt_Sales', 'private', 'int', 'i02', NULL);
        INSERT INTO public.registry_fields (project_id, id, event_type_id, name, field_type, slot, entity_id)
        VALUES (1, 'fld_Buyer', 'evt_Sales', 'buyer', 'string', 'actor', 'ent_PersonA'),
               (1, 'fld_Prospect', 'evt_Trial', 'prospect', 'string', 'actor', 'ent_PersonB'),
               (1, 'fld_SalesAccount', 'evt_Sales', 'customer', 'string', 'account', 'ent_Org'),
               (1, 'fld_TrialAccount', 'evt_Trial', 'customer', 'string', 'account', 'ent_Org');
    """)


def scoped(db, sql, project=1):
    return db.query(f"SET LOCAL bind.project_id = '{project}'; {sql}", "bind_api")


def state(db, project=1):
    return scoped(db, """
        SELECT coalesce((SELECT head_revision FROM public.dashboards), 0),
               (SELECT count(*) FROM public.dashboards),
               (SELECT count(*) FROM public.dashboard_revisions),
               (SELECT count(*) FROM public.dashboard_changelog)
    """, project)


def verify_authority(db):
    user = "87008fce-8dde-4d42-a0bb-4e81595b53ca"
    org = db.query("SELECT id FROM public.organizations WHERE slug = 'one'")
    db.query(f"""
        INSERT INTO public.users (id) VALUES ('{user}');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES ('{org}', '{user}', 'member');
    """)
    check = f"""
        SET LOCAL bind.org_id = '{org}';
        SET LOCAL bind.user_id = '{user}';
        SET LOCAL bind.project_id = '1';
        SELECT public.dashboard_user_can_edit(1, '{user}'),
               public.dashboard_user_can_edit(2, '{user}'),
               public.dashboard_lock_save_basis(1, registry_epoch, deletion_epoch)
        FROM public.dashboard_save_basis(1);
    """
    assert db.query(check, "bind_api") == "t|f|t"
    assert db.query(f"""
        BEGIN;
        SET LOCAL bind.org_id = '{org}';
        SET LOCAL bind.user_id = '{user}';
        SET LOCAL bind.project_id = '1';
        SELECT public.dashboard_publish_revision(1, NULL, '{{"spec_version":1,"pages":[],"items":[]}}',
            'user', '{user}', 'manual_edit', 'Fixture', '[]');
        SELECT public.dashboard_publish_user_revert(1, 1, 1,
            '{{"spec_version":1,"pages":[],"items":[]}}', '[]', NULL, NULL);
        ROLLBACK;
    """, "bind_api") == "1\n2"
    db.query(f"UPDATE public.memberships SET role = 'viewer' WHERE user_id = '{user}'")
    assert db.query(check, "bind_api") == "f|f|t"
    assert db.query("""SELECT pg_get_userbyid(proowner) FROM pg_proc
                       WHERE oid = 'public.dashboard_user_can_edit(bigint,uuid)'::regprocedure""") == "bind_migrator"
    print("PASS editor, epoch and audited publication checks under the deployed database roles")


def series(item_id="itm_AAAA", field="fld_Price", *, days=7, compare=False):
    timing = {"range": f"{days}d", "interval": "auto"}
    if compare:
        timing["compare"] = "previous_period"
    return {
        "id": item_id, "primitive": "timeseries", "title": "Sales",
        "query": {
            "kind": "series", "source": {"event": "evt_Sales"}, "time": timing,
            "measures": [{"name": "sales", "agg": "sum", "field": field}],
        },
        "config": {"style": "line"}, "layout": {"w": 8, "h": 4},
        "ownership": {"origin": "user", "pinned": False, "user_modified": []},
    }


def snapshot(*items):
    return {
        "spec_version": 1,
        "pages": [{
            "id": "pg_Sales", "title": "Sales", "sections": [
                {"id": "sec_1", "title": "Overview", "items": [item["id"] for item in items]},
            ],
        }],
        "items": items,
    }


@contextmanager
def clickhouse(anchor):
    project = f"bind-dashboard-save-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", project, "-f", STORAGE / "docker-compose.yml"]
    try:
        subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                       check=True, timeout=90)
        port = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
        endpoint = f"http://{port}"
        migrations = MIGRATIONS["read_migrations"]("clickhouse", MIGRATIONS["CLICKHOUSE_FILENAME"])
        MIGRATIONS["migrate_clickhouse"](MIGRATIONS["ClickHouse"](endpoint, "bind", "default", ""), migrations)
        ch = CHClient(endpoint, user="default", password="")
        version = ch.execute("SELECT version()")
        print(f"ClickHouse {version}", flush=True)
        ch.execute("CREATE USER save_dash IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
        ch.execute("CREATE USER save_dash_long IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_long_range_role")
        ch.execute("CREATE USER save_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
        ts = (anchor - timedelta(days=1)).strftime("%Y-%m-%d %H:%M:%S")
        rows = []
        for project, amount in ((1, 42), (2, 800)):
            rows.append(dict(ts=ts, ingest_ts=ts, retention_days=396, project_id=project,
                             event_id=1, template_id=99, parser_version=1, rec_seq=project, i01=amount))
        payload = "\n".join(map(json.dumps, rows))
        ch.execute(f"INSERT INTO bind.events FORMAT JSONEachRow\n{payload}", user="save_seed")
        yield endpoint
    finally:
        subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


def verify(binary, path, db, anchor, check_clickhouse):
    organizations = dict(row.split("|") for row in db.query("SELECT id, org_id FROM public.projects").splitlines())

    def save(spec, *, project=1, head=0, actor="user", mode="", budget=1000, ch="", org=None):
        path.write_text(json.dumps(spec))
        proc = subprocess.run(
            [binary], text=True, capture_output=True, check=True, timeout=21,
            env={**os.environ, "SAVE_PG_URL": db.url("bind_api", "bind_test"),
                 "SAVE_SNAPSHOT": str(path), "SAVE_PROJECT": str(project),
                 "SAVE_ORG": organizations[str(project)] if org is None else org,
                 "SAVE_HEAD": str(head), "SAVE_ACTOR": actor, "SAVE_EXECUTION": mode,
                 "SAVE_BUDGET": str(budget), "SAVE_NOW_NS": str(int(anchor.timestamp()) * 10**9),
                 "SAVE_CLICKHOUSE": ch},
        )
        return proc.stdout.splitlines()

    def reject(spec, stage, reason, *, compile_count=0, executions=0, **kwargs):
        before = (state(db), state(db, 2))
        lines = save(spec, **kwargs)
        assert len(lines) == compile_count + executions + 1, lines
        assert lines.count("compile") == compile_count, lines
        assert sum(line.startswith("execute ") for line in lines) == executions, lines
        assert lines[-1].startswith(f"rejected dashboard_validation_{stage} "), lines
        assert reason in lines[-1], lines
        assert (state(db), state(db, 2)) == before, lines

    invalid = series() | {"config": {"unknown": True}}
    reject(snapshot(invalid), "shape", "unknown")
    misplaced = snapshot(series())
    misplaced["pages"][0]["sections"][0]["items"].append("itm_AAAA")
    reject(misplaced, "shape", "must appear in exactly one section")
    retired = series("itm_BBBB", "fld_OldPrice")
    reject(snapshot(series(), retired), "references", "field fld_OldPrice is retired")
    note = series() | {"primitive": "note", "config": {"text": "{{sales}}", "bindings": {
        "sales": {"query": retired["query"] | {"kind": "scalar", "time": {"range": "7d"}}},
    }}}
    del note["query"]
    reject(snapshot(note), "references", "itm_AAAA/bindings/sales: field fld_OldPrice is retired")
    reject(snapshot(series(field="fld_Private")), "references", "field fld_Private is unknown in this project")
    reject(snapshot(series(field="fld_Text")), "references", "field fld_Text must be numeric")
    reject(snapshot(series()), "references", "registry is unavailable for the authorized project", org=organizations["2"])
    filtered = series()
    filtered["query"]["filters"] = [{"field": "fld_Price", "op": "eq", "value": True}]
    reject(snapshot(filtered), "references", "operator does not match field fld_Price")
    funnel = series() | {
        "primitive": "funnel", "config": {},
        "query": {"kind": "funnel", "source": {"events": ["evt_Sales", "evt_Trial"]},
                  "steps": [{"event": "evt_Sales"}, {"event": "evt_Trial"}],
                  "window": "1d", "time": {"range": "7d"}},
    }
    reject(snapshot(funnel), "references", "must share entity actor")
    account_funnel = funnel | {"query": funnel["query"] | {"entity": "account"}}
    reject(snapshot(account_funnel), "compilation", "fixture compiles scalar and series only", compile_count=1)
    assert state(db) == "0|0|0|0"
    print("PASS closed ItemSpec shape and scoped references precede compilation, execution and writes", flush=True)

    typed = series(field="fld_Ratio", days=8)
    typed["query"]["filters"] = [{"field": "fld_Flag", "op": "eq", "value": True}]
    reject(snapshot(typed), "compilation", "fixture time range is unsupported", compile_count=1)
    assert save(snapshot(retired), project=2)[-1] == "saved 1"
    assert state(db, 2) == "1|1|1|1" and state(db) == "0|0|0|0"
    print("PASS same field ID is accepted only in its active project", flush=True)

    for mode in ("slow", "reads", "rows", "driver-error"):
        reject(snapshot(series()), "execution", "itm_AAAA", compile_count=1, executions=1, mode=mode)
    for mode, reason in (("empty", "no display data"), ("zero", "only zeros"), ("groups", "25 groups")):
        reject(snapshot(series()), "health", reason, compile_count=1, executions=1, mode=mode, actor="agent")
    pair = snapshot(series(), series("itm_BBBB"))
    reject(pair, "budget", "150 ms exceeds", compile_count=2, executions=2, budget=100, actor="agent")
    lines = save(pair, actor="chat", mode="zero", budget=100)
    assert lines == ["compile", "compile", "execute 5000 500000000 10000", "execute 5000 500000000 10000", "saved 1"], lines
    prior = scoped(db, "SELECT snapshot FROM public.dashboard_revisions WHERE revision = 1")
    for item in json.loads(prior)["items"]:
        validation = item["validation"]
        record = validation["queries"][0]
        assert record["row_count"] == 12 and len(record["sample_rows"]) == 10, record
        assert record["duration_ms"] == 75 and record["rows_read"] == 100, record
        assert validation["refresh_interval_ms"] == 60000 and len(validation["warnings"]) == 2
    assert "rejected dashboard_save_stale_head" == save(snapshot(series()))[-1]
    assert state(db) == "1|1|1|1"
    print("PASS execution ceilings, agent health failures, chat warnings, page refresh budgets and stale heads", flush=True)

    for days, timeout in ((30, 5000), (31, 15000)):
        lines = save(snapshot(series(days=days, compare=True)))
        assert lines == ["compile", f"execute {timeout} 500000000 10000", "rejected dashboard_save_stale_head"], lines
    assert state(db) == "1|1|1|1"
    print("PASS hot and long-range ceilings account for the previous period", flush=True)

    if not check_clickhouse:
        return
    with clickhouse(anchor) as ch:
        for revision, days, timeout in ((2, 30, 5000), (3, 31, 15000)):
            lines = save(snapshot(series(days=days, compare=True)), head=revision - 1, mode="real", ch=ch)
            assert lines == ["compile", f"execute {timeout} 500000000 10000", f"saved {revision}"], lines
            current = scoped(db, f"SELECT snapshot FROM public.dashboard_revisions WHERE revision = {revision}")
            record = json.loads(current)["items"][0]["validation"]["queries"][0]
            assert "project_id = 1" in record["sql"], record
            assert record["row_count"] == 1 and record["rows_read"] > 0 and record["duration_ms"] >= 0, record
            assert record["long_range"] == (timeout == 15000) and int(record["sample_rows"][0]["m0"]) == 42
    assert state(db) == "3|1|3|3"
    assert scoped(db, "SELECT snapshot FROM public.dashboard_revisions WHERE revision = 1") == prior
    print("PASS live Series SQL, both dashboard ClickHouse profiles, and immutable execution evidence", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="store_true", help="also run the saved query in disposable ClickHouse")
    args = parser.parse_args()
    meshc = os.environ.get("MESHC") or ROOT / ".build/toolchain/bin/meshc"
    anchor = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    with TemporaryDirectory(prefix="bind-dashboard-save-") as tmp:
        work = Path(tmp)
        binary = work / "dashboard-save"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        with POSTGRES(work) as db:
            print(db.query("SELECT version()", database="postgres"), flush=True)
            seed_registry(db)
            verify_authority(db)
            verify(binary, work / "snapshot.json", db, anchor, args.clickhouse)


if __name__ == "__main__":
    main()
