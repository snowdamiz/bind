#!/usr/bin/env python3
"""Verify the alert-rule storage foundation on disposable PostgreSQL."""

import argparse
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
FIXTURE = runpy.run_path(str(HERE.parent / "indexing/verify.py"))
Postgres = FIXTURE["Postgres"]
stored_schema = FIXTURE["stored_schema"]
MIGRATION = "20261205031424_alert_rules"
OWNER = "bind_migrator"
ORG = "10000000-0000-0000-0000-000000000001"
USER = "20000000-0000-0000-0000-000000000001"
PROJECT = 101
TABLES = ("alert_rule_versions", "alert_rules")
SIGNATURE = "public.alert_append_rule_version(bigint,text,bigint,jsonb,jsonb,uuid)"
RUNTIME_ROLES = ("bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
                 "bind_worker", "bind_worker_sandbox", "ops_agent")

# Section 12's canonical example, followed by examples of the other seven
# types. These are storage data, not results from a semantic validator.
THRESHOLD = {
    "id": "alr_01JDB2K8P0",
    "spec_version": 1,
    "name": "Checkout P95 above 800 ms",
    "type": "threshold",
    "severity": "critical",
    "enabled": True,
    "query": {
        "kind": "scalar",
        "source": {"event": "evt_01JD8Q2KZZ"},
        "measures": [{"name": "p95", "agg": "p95", "field": "fld_01JD8Q2M9C"}],
        "filters": [{"field": "env", "op": "eq", "value": "production"}],
    },
    "condition": {"measure": "p95", "op": "gt", "value": 800, "resolve_value": 700},
    "window": "5m",
    "every": "1m",
    "for": "5m",
    "resolve_after": "5m",
    "delay": "60s",
    "no_data": "keep",
    "incident_per": "rule",
    "channels": ["chn_01JDB2M001"],
    "renotify": "4h",
    "ownership": {"origin": "user", "pinned": False, "user_modified": []},
    "provenance": {"created_by": "chat", "reason": "Asked for in thread thr_01JDB2J9AA."},
}
MEASURED = {"execution": "measured", "rows_read": 120, "result_rows": 1,
            "duration_ms": 8, "source": "ir", "statements": 1}
ROLLUP = MEASURED | {"source": "rollup"}
NOT_APPLICABLE = {"execution": "not_applicable"}
COMMON = {key: value for key, value in THRESHOLD.items()
          if key not in ("id", "name", "type", "query", "condition", "ownership", "provenance")}
BUILTIN = {"builtin": "log_count", "scope": {"env": "production"}, "group_by": ["service"]}
SYSTEM = {"ownership": {"origin": "system", "pinned": False, "user_modified": []},
          "provenance": {"created_by": "system", "reason": "Fixture system-rule example."}}


def example(kind, extra, validation, system=False):
    spec = COMMON | {
        "id": "alr_" + kind.replace("_", ""),
        "name": kind.replace("_", " ").capitalize(), "type": kind,
        "ownership": THRESHOLD["ownership"], "provenance": THRESHOLD["provenance"],
    } | extra
    if system:
        spec |= SYSTEM
    return spec, validation, None if system else USER


EXAMPLES = [
    (THRESHOLD, MEASURED, USER),
    example("change", {"query": BUILTIN, "condition": {"measure": "count"},
                       "offset": "window", "pct": 25, "direction": "up", "min_delta": 10}, ROLLUP),
    example("anomaly", {"query": BUILTIN, "condition": {"measure": "count"},
                        "k": 3, "direction": "up", "min_delta": 10}, ROLLUP),
    example("absence", {"query": BUILTIN, "condition": {"measure": "count"},
                        "lookback": "24h"}, ROLLUP),
    example("ingestion_stopped", {"query": BUILTIN | {"group_by": ["env", "service"]},
                                  "for": "15m", "window": "15m"}, ROLLUP, system=True),
    example("quota", {"thresholds": [80, 100], "every": "5m"}, NOT_APPLICABLE, system=True),
    example("new_error_template", {"env": "production", "min_count": 5}, NOT_APPLICABLE),
    example("drift", {"level": "warning"}, NOT_APPLICABLE),
]


def check(label, actual, expected):
    print(f"{label}: {'PASS' if actual == expected else 'FAIL'}", flush=True)
    assert actual == expected, (label, actual, expected)


def scoped(sql):
    return f"SET LOCAL bind.org_id = '{ORG}'; SET LOCAL bind.project_id = '{PROJECT}'; {sql}"


def owner(db, sql):
    return db.query(scoped(sql), OWNER)


def json_literal(value):
    return f"$fixture${json.dumps(value)}$fixture$::jsonb"


def append(spec, validation, user, expected=None):
    head = "NULL" if expected is None else str(expected)
    actor = "NULL" if user is None else f"'{user}'::uuid"
    return (f"SELECT public.alert_append_rule_version({PROJECT}, '{spec['id']}', {head}, "
            f"{json_literal(spec)}, {json_literal(validation)}, {actor})")


def seed(db):
    owner(db, f"""
        INSERT INTO public.users (id, display_name) VALUES ('{USER}', 'Fixture author');
        INSERT INTO public.organizations (id, slug, name) VALUES ('{ORG}', 'fixture-org', 'Fixture');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES ('{ORG}', '{USER}', 'member');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
        VALUES ({PROJECT}, '{ORG}', 'fixture-project', 'Fixture project');
    """)


def base_rows(db):
    return owner(db, """
        SELECT id, slug, name FROM public.organizations;
        SELECT id, display_name FROM public.users;
        SELECT org_id, user_id, role FROM public.memberships;
        SELECT id, org_id, slug, name, access FROM public.projects;
    """)


def history(db):
    return db.query("SELECT * FROM public.bind_schema_migrations ORDER BY filename", OWNER)


def rows(db):
    return owner(db, """
        SELECT project_id, id, head_version FROM public.alert_rules ORDER BY id;
        SELECT project_id, rule_id, version, spec, validation, actor_user_id, created_at
        FROM public.alert_rule_versions ORDER BY rule_id, version;
    """)


def verify_catalog(db):
    catalog = db.query("""
        SELECT c.relname, k.contype, pg_get_constraintdef(k.oid)
        FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid
        WHERE c.relnamespace = 'public'::regnamespace
            AND c.relname IN ('alert_rules', 'alert_rule_versions')
            AND k.contype IN ('c', 'f', 'p')
        ORDER BY 1, 2, 3
    """)
    print("Actual alert constraints:\n" + catalog, flush=True)
    constraints = catalog.splitlines()
    expected = (
        "alert_rule_versions|f|FOREIGN KEY (project_id, rule_id) REFERENCES alert_rules(project_id, id) ON DELETE CASCADE",
        "alert_rule_versions|p|PRIMARY KEY (project_id, rule_id, version)",
        "alert_rules|f|FOREIGN KEY (project_id, id, head_version) REFERENCES alert_rule_versions(project_id, rule_id, version) DEFERRABLE INITIALLY DEFERRED",
        "alert_rules|f|FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE",
        "alert_rules|p|PRIMARY KEY (project_id, id)",
    )
    check("catalog primary and foreign keys", sorted(line for line in constraints if "|c|" not in line), sorted(expected))
    checks = [line for line in constraints if "|c|" in line]
    check("catalog checks", len(checks), 4)
    spec_check = next(line for line in checks if "jsonb_typeof(spec)" in line)
    assert all(fragment in spec_check for fragment in (
        "jsonb_typeof(validation)", "spec_version", "rule_id", "measured", "not_applicable", "IS TRUE",
        *(kind["type"] for kind, _, _ in EXAMPLES),
    )), spec_check
    assert any("head_version > 0" in line for line in checks)
    assert any("version > 0" in line and "head_version" not in line for line in checks)
    assert any("^alr_[A-Za-z0-9]{4,64}$" in line for line in checks)
    check("column types and nullability", db.query("""
        SELECT c.relname, a.attname, format_type(a.atttypid,a.atttypmod), a.attnotnull
        FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
        WHERE c.relnamespace = 'public'::regnamespace
          AND c.relname IN ('alert_rules', 'alert_rule_versions')
          AND a.attnum > 0 AND NOT a.attisdropped
        ORDER BY c.relname, a.attnum
    """), "\n".join((
        "alert_rule_versions|project_id|bigint|t", "alert_rule_versions|rule_id|text|t",
        "alert_rule_versions|version|bigint|t", "alert_rule_versions|spec|jsonb|t",
        "alert_rule_versions|validation|jsonb|t", "alert_rule_versions|actor_user_id|uuid|f",
        "alert_rule_versions|created_at|timestamp with time zone|t",
        "alert_rules|project_id|bigint|t", "alert_rules|id|text|t", "alert_rules|head_version|bigint|t",
    )))
    check("owner, forced RLS, canonical project policy and owner-only ACLs", db.query(f"""
        SELECT c.relname, c.relowner = '{OWNER}'::regrole, c.relrowsecurity, c.relforcerowsecurity,
            p.polcmd = '*' AND p.polpermissive AND p.polroles = ARRAY[0::oid]
                AND p.polwithcheck IS NULL
                AND pg_get_expr(p.polqual, p.polrelid) = (
                    SELECT pg_get_expr(polqual, polrelid) FROM pg_policy
                    WHERE polrelid = 'public.dashboards'::regclass AND polname = 'dashboards_scope'),
            NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl, acldefault('r', c.relowner)))
                        WHERE grantee <> c.relowner)
        FROM pg_class c JOIN pg_policy p ON p.polrelid = c.oid
        WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('alert_rules', 'alert_rule_versions')
        ORDER BY c.relname
    """), "\n".join(f"{table}|t|t|t|t|t" for table in TABLES))
    check("append function is owner-only, invoker, non-bypass owner", db.query(f"""
        SELECT p.proowner = '{OWNER}'::regrole, NOT p.prosecdef,
            NOT r.rolsuper AND NOT r.rolbypassrls,
            NOT EXISTS (SELECT FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner)))
                        WHERE grantee <> p.proowner)
        FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
        WHERE p.oid = '{SIGNATURE}'::regprocedure
    """), "t|t|t|t")
    for role in RUNTIME_ROLES:
        check(f"{role} catalog ACLs (no table, column or function access)", db.query(f"""
            SELECT c.relname, NOT r.rolsuper AND NOT r.rolbypassrls,
                NOT has_table_privilege(r.oid,c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'),
                NOT has_any_column_privilege(r.oid,c.oid,'SELECT,INSERT,UPDATE,REFERENCES'),
                NOT has_function_privilege(r.oid,'{SIGNATURE}'::regprocedure,'EXECUTE')
            FROM pg_class c CROSS JOIN pg_roles r
            WHERE c.relnamespace = 'public'::regnamespace
              AND c.relname IN ('alert_rules', 'alert_rule_versions') AND r.rolname = '{role}'
            ORDER BY c.relname
        """), "\n".join(f"{table}|t|t|t|t" for table in TABLES))


def populate(db):
    for spec, validation, actor in EXAMPLES:
        check(f"append {spec['type']} version 1", owner(db, append(spec, validation, actor)), "1")
    data = json.loads(owner(db, """
        SELECT jsonb_agg(jsonb_build_array(v.spec,v.validation,v.actor_user_id) ORDER BY v.rule_id)
        FROM public.alert_rules r JOIN public.alert_rule_versions v
            ON (r.project_id,r.id,r.head_version) = (v.project_id,v.rule_id,v.version)
    """))
    check("all eight types, exact spec, fixture cost and actor round trip through the head",
          data, [list(example) for example in sorted(EXAMPLES, key=lambda entry: entry[0]["id"])])
    check("eight heads and versions, timestamps present", owner(db, """
        SELECT (SELECT count(*) FROM public.alert_rules WHERE head_version = 1),
               count(*), count(created_at) FROM public.alert_rule_versions
    """), "8|8|8")


def verify_edits(db):
    edit = THRESHOLD | {"name": "Checkout P95 above 900 ms",
                        "condition": THRESHOLD["condition"] | {"value": 900}}
    revert = THRESHOLD
    initial = rows(db)
    check("ordinary duplicate create sees an existing head",
          owner(db, append(THRESHOLD, MEASURED, USER)), "alert_head_conflict")
    check("unchanged after duplicate create", rows(db), initial)
    check("ordinary missing prior head", owner(db, append(
        THRESHOLD | {"id": "alr_missing"}, MEASURED, USER, 1)), "alert_not_found")
    check("unchanged after missing head", rows(db), initial)
    check("edit advances the current head", owner(db, append(edit, MEASURED, USER, 1)), "2")
    version_two = rows(db)
    check("stale edit returns conflict", owner(db, append(revert, MEASURED, USER, 1)), "alert_head_conflict")
    check("stale edit leaves history unchanged", rows(db), version_two)
    check("caller rollback returns provisional next version", db.query(
        f"BEGIN; {scoped(append(revert, MEASURED, USER, 2))}; ROLLBACK", OWNER), "3")
    check("caller rollback leaves old head and history", rows(db), version_two)
    # Two ordinary owners editing the same loaded head: one advances it, the
    # second waits on the row and observes that its expected head is stale.
    first, second = db.race(scoped(append(revert, MEASURED, USER, 2)),
                            scoped(append(edit, MEASURED, USER, 2)), OWNER, OWNER)
    check("concurrent current and stale edits", (first, second), (["3"], "alert_head_conflict"))
    record = json.loads(owner(db, f"""
        SELECT jsonb_agg(jsonb_build_array(v.version,v.spec,v.validation,v.actor_user_id)
                         ORDER BY v.version)
        FROM public.alert_rule_versions v WHERE v.rule_id = '{THRESHOLD['id']}'
    """))
    check("revert creates version 3, original version history remains",
          record, [[1, THRESHOLD, MEASURED, USER], [2, edit, MEASURED, USER], [3, revert, MEASURED, USER]])
    check("head resolves to version 3", owner(db, f"""
        SELECT r.head_version, v.version FROM public.alert_rules r JOIN public.alert_rule_versions v
            ON (r.project_id,r.id,r.head_version) = (v.project_id,v.rule_id,v.version)
        WHERE r.id = '{THRESHOLD['id']}'
    """), "3|3")


def reverse(db, pairs, last_sql):
    command = db.psql(OWNER, "bind_test") + ["-1"]
    for _, down in reversed(pairs):
        command += ["-f", ROOT / "db/migrations/postgres" / down.filename]
    subprocess.run([*command, "-c", last_sql], check=True, timeout=30)


def check_scratch(db):
    size_kib = int(subprocess.check_output(["du", "-sk", db.work], text=True).split()[0])
    print(f"Owned cluster storage: {size_kib} KiB", flush=True)
    assert size_kib < 1024 * 1024
    assert shutil.disk_usage(db.work).free >= 12 * 1024**3


def verify(db):
    print(db.query("SELECT version()", database="postgres"), flush=True)
    assert db.query("SHOW server_version_num", database="postgres") in ("170011", "180007")
    check("private Unix socket, no TCP and C locale", db.query("""
        SELECT current_setting('listen_addresses') = '', inet_server_addr() IS NULL,
               datcollate, datctype FROM pg_database WHERE datname = current_database()
    """, database="postgres"), "t|t|C|C")
    roles = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=roles.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    current = f"{MIGRATION}.up.sql"
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= current]
    assert len(pairs) == 14 and pairs[-1][0].filename == current
    up, down = pairs[-1]
    url = db.url(OWNER, "bind_test")

    empty = stored_schema(db)
    runner["migrate_postgres"](url, pairs[:-1])
    seed(db)
    prior_rows, prior_schema, prior_history = base_rows(db), stored_schema(db), history(db)
    check("canonical predecessor count", len(prior_history.splitlines()), 13)
    runner["migrate_postgres"](url, pairs)
    upgraded, upgraded_history = stored_schema(db), history(db)
    check("upgrade keeps prior history", upgraded_history.rsplit("\n", 1)[0], prior_history)
    check("canonical pair count", len(upgraded_history.splitlines()), 14)
    assert upgraded_history.splitlines()[-1].startswith(f"{current}|{up.sha256}|{down.sha256}|")
    check("upgrade keeps existing account and project rows", base_rows(db), prior_rows)
    verify_catalog(db)
    populate(db)
    verify_edits(db)
    saved = rows(db)
    runner["migrate_postgres"](url, pairs)
    check("upgrade no-op replay keeps history, schema and rows",
          (history(db), stored_schema(db), rows(db)), (upgraded_history, upgraded, saved))
    check_scratch(db)

    reverse(db, [pairs[-1]], f"DELETE FROM public.bind_schema_migrations WHERE filename = '{current}'")
    check("candidate down restores prior schema, history and rows",
          (stored_schema(db), history(db), base_rows(db)), (prior_schema, prior_history, prior_rows))
    runner["migrate_postgres"](url, pairs)
    check("candidate reapply restores schema and empty alert tables",
          (stored_schema(db), rows(db)), (upgraded, ""))
    reverse(db, pairs, "DROP TABLE public.bind_schema_migrations")
    check("all 14 down migrations restore the empty schema", stored_schema(db), empty)

    runner["migrate_postgres"](url, pairs)
    check("clean 14-pair install matches upgraded schema", stored_schema(db), upgraded)
    clean_history = history(db)
    check("clean history matches upgrade checksum pairs",
          [line.split("|")[:3] for line in clean_history.splitlines()],
          [line.split("|")[:3] for line in upgraded_history.splitlines()])
    seed(db)
    verify_catalog(db)
    populate(db)
    verify_edits(db)
    owner(db, f"DELETE FROM public.projects WHERE id = {PROJECT}")
    check("ordinary project deletion cascades all rule heads and version history", owner(db, """
        SELECT (SELECT count(*) FROM public.projects), (SELECT count(*) FROM public.alert_rules),
               (SELECT count(*) FROM public.alert_rule_versions)
    """), "0|0|0")
    check("project deletion leaves the organization and author", owner(db, """
        SELECT (SELECT count(*) FROM public.organizations), (SELECT count(*) FROM public.users)
    """), "1|1")
    runner["migrate_postgres"](url, pairs)
    check("clean replay keeps schema, history and empty alert tables",
          (stored_schema(db), history(db), rows(db)), (upgraded, clean_history, ""))
    check_scratch(db)
    print("PASS alert-rule storage only; no semantic validation, route authority or evaluation tested", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diagnostics-dir", type=Path, required=True)
    args = parser.parse_args()
    args.diagnostics_dir.mkdir(parents=True, exist_ok=True)
    assert __debug__, "fixture assertions must be enabled"
    os.environ["LC_ALL"] = "C"
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    with TemporaryDirectory(prefix="bind-ar-") as work:
        empty_config = Path(work) / "empty-config"
        empty_config.touch(mode=0o600)
        os.environ["PGPASSFILE"] = str(empty_config)
        os.environ["PGSERVICEFILE"] = str(empty_config)
        assert shutil.disk_usage(work).free >= 12 * 1024**3
        try:
            with Postgres(work) as db:
                verify(db)
        finally:
            log = Path(work) / "postgres.log"
            if log.exists():
                shutil.copyfile(log, args.diagnostics_dir / "postgres.log")


if __name__ == "__main__":
    main()
