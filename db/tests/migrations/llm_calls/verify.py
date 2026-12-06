#!/usr/bin/env python3
"""Verify finalized LLM call facts on disposable PostgreSQL."""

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
MIGRATION = "20261205173806_llm_calls"
OWNER = "bind_migrator"
RUNTIME_ROLES = ("bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
                 "bind_worker", "bind_worker_sandbox", "ops_agent")
ORG = "10000000-0000-0000-0000-000000000001"
USER = "20000000-0000-0000-0000-000000000001"
RUN = "30000000-0000-0000-0000-000000000001"
PROJECTS = (101, 102)
START = "2026-12-05T10:00:00+00:00"
END = "2026-12-05T10:00:01+00:00"

COLUMNS = ("project_id", "run_id", "turn", "call_id", "purpose", "tier", "model", "provider",
           "shapes", "started_at", "finalized_at", "status", "http_status", "prompt_tokens",
           "cached_tokens", "completion_tokens", "reasoning_tokens", "cost_usd", "latency_ms",
           "finish_reason")


def fact(number, **changes):
    return dict(zip(COLUMNS, (
        101, RUN, 3, f"40000000-0000-0000-0000-{number:012d}", "chat.answer", "fast",
        "deepseek/deepseek-v4-flash", "wafer/us", 0, START, END, "ok", 200,
        1800, 1200, 350, 100, "0.000000000123456789", 950, "stop",
    ))) | changes


# Two actual calls have identical metadata but different call IDs. A further
# actual retry, strong escalation, and a failed call still belong to that turn.
# No live requests or provider-derived assertions are made by these fixtures.
FACTS = (
    fact(1),
    fact(2),
    fact(3, status="length", finish_reason="length", completion_tokens=1500,
         reasoning_tokens=1500, cost_usd="0.012345678901234567"),
    fact(4, tier="strong", model="openai/gpt-6.2-sol", provider="azure/us",
         status="invalid_json", cost_usd="0.010000000000000001"),
    fact(5, status="timeout", provider=None, http_status=None, prompt_tokens=None,
         cached_tokens=None, completion_tokens=None, reasoning_tokens=None,
         cost_usd=None, finish_reason=None),
    fact(6, status="provider_error", provider=None, http_status=503,
         prompt_tokens=None, cached_tokens=None, completion_tokens=None, reasoning_tokens=None,
         cost_usd=None, finish_reason=None),
    fact(7, status="guard_blocked", provider=None, http_status=None, prompt_tokens=0,
         cached_tokens=0, completion_tokens=0, reasoning_tokens=0, cost_usd="0",
         latency_ms=None, finish_reason=None),
    fact(8, turn=4, cost_usd="0"),
    fact(9, run_id="30000000-0000-0000-0000-000000000002", turn=0,
         purpose="structure.enrich", shapes=24, cost_usd="0.000042000000001"),
    fact(10, project_id=102, cost_usd="0.05"),
)


def check(label, actual, expected):
    print(f"{label}: {'PASS' if actual == expected else 'FAIL'}", flush=True)
    assert actual == expected, (label, actual, expected)


def owner(db, sql, project=101):
    return db.query(f"SET LOCAL bind.org_id = '{ORG}'; "
                    f"SET LOCAL bind.project_id = '{project}'; {sql}", OWNER)


def seed(db):
    owner(db, f"""
        INSERT INTO public.users (id, display_name) VALUES ('{USER}', 'Fixture author');
        INSERT INTO public.organizations (id, slug, name) VALUES ('{ORG}', 'fixture-org', 'Fixture');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES ('{ORG}', '{USER}', 'member');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
        VALUES (101, '{ORG}', 'first', 'First project'), (102, '{ORG}', 'second', 'Second project');
    """)


def base_rows(db):
    return owner(db, """
        SELECT id, display_name FROM public.users ORDER BY id;
        SELECT id, slug, name FROM public.organizations ORDER BY id;
        SELECT org_id, user_id, role FROM public.memberships ORDER BY org_id, user_id;
        SELECT id, org_id, slug, name, access FROM public.projects ORDER BY id;
    """)


def history(db):
    return db.query("SELECT * FROM public.bind_schema_migrations ORDER BY filename", OWNER)


def literal(value):
    if value is None:
        return "NULL"
    if isinstance(value, int):
        return str(value)
    return "'" + value.replace("'", "''") + "'"


def insert(fact):
    return (f"INSERT INTO public.llm_calls ({', '.join(COLUMNS)}) "
            f"VALUES ({', '.join(literal(fact[column]) for column in COLUMNS)}) "
            "ON CONFLICT (project_id, call_id) DO NOTHING RETURNING call_id")


def facts(db, project):
    cols = ", ".join("cost_usd::text AS cost_usd" if col == "cost_usd" else col
                     for col in COLUMNS)
    return json.loads(owner(db, f"""
        SELECT coalesce(json_agg(f ORDER BY f.call_id), '[]'::json)
        FROM (SELECT {cols} FROM public.llm_calls) f
    """, project))


def saved_rows(db):
    # Include the surrogate identity and complete row representation in replay checks.
    return tuple(owner(db, "SELECT * FROM public.llm_calls ORDER BY call_id", p) for p in PROJECTS)


def verify_facts(db):
    for row in FACTS:
        check(f"insert ordinary call fact {row['call_id'][-2:]}",
              owner(db, insert(row), row["project_id"]), row["call_id"])
    for project in PROJECTS:
        check(f"project {project} exact scoped fact round trip", facts(db, project),
              [row for row in FACTS if row["project_id"] == project])
    initial = saved_rows(db)
    for row in FACTS:
        check(f"exact database replay of {row['call_id'][-2:]} inserts no row",
              owner(db, insert(row), row["project_id"]), "")
    check("all replayed facts and original IDs remain exact", saved_rows(db), initial)
    check("same owning run/turn holds six provider calls and one blocked fact, all distinct",
          owner(db, f"""
              SELECT count(*), count(DISTINCT call_id),
                  count(*) FILTER (WHERE status <> 'guard_blocked'),
                  count(*) FILTER (WHERE status = 'guard_blocked')
              FROM public.llm_calls WHERE run_id = '{RUN}' AND turn = 3
          """), "7|7|6|1")
    check("zero guard fact has no provider/HTTP/finish and exactly zero usage and cost",
          owner(db, """
              SELECT prompt_tokens, cached_tokens, completion_tokens, reasoning_tokens,
                  cost_usd, provider IS NULL, http_status IS NULL, finish_reason IS NULL
              FROM public.llm_calls WHERE status = 'guard_blocked'
          """), "0|0|0|0|0|t|t|t")
    check("unreported usage/cost is distinct from actual zero and blocked zero",
          owner(db, """
              SELECT count(*) FILTER (WHERE cost_usd IS NULL),
                  count(*) FILTER (WHERE cost_usd = 0 AND status <> 'guard_blocked'),
                  count(*) FILTER (WHERE cost_usd = 0 AND status = 'guard_blocked'),
                  count(*) FILTER (WHERE prompt_tokens IS NULL)
              FROM public.llm_calls
          """), "2|1|1|2")
    check("exact known charge sum with unknowns counted separately (not total spend)",
          owner(db, """
              SELECT sum(cost_usd) = 0.022387679148149146::numeric,
                  count(cost_usd), count(*) - count(cost_usd)
              FROM public.llm_calls
          """), "t|7|2")


def verify_catalog(db):
    check("column types, identity, nullability and absence of data defaults", db.query("""
        SELECT a.attname, format_type(a.atttypid,a.atttypmod), a.attnotnull,
               a.attidentity, a.atthasdef
        FROM pg_attribute a WHERE a.attrelid = 'public.llm_calls'::regclass
               AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
    """), "\n".join((
        "id|bigint|t|a|f", "project_id|bigint|t||f", "run_id|uuid|t||f",
        "turn|integer|t||f", "call_id|uuid|t||f", "purpose|text|t||f",
        "tier|text|t||f", "model|text|t||f", "provider|text|f||f",
        "shapes|integer|t||f", "started_at|timestamp with time zone|t||f",
        "finalized_at|timestamp with time zone|t||f", "status|text|t||f",
        "http_status|integer|f||f", "prompt_tokens|integer|f||f",
        "cached_tokens|integer|f||f", "completion_tokens|integer|f||f",
        "reasoning_tokens|integer|f||f", "cost_usd|numeric|f||f",
        "latency_ms|integer|f||f", "finish_reason|text|f||f",
    )))
    constraints = db.query("""
        SELECT contype, pg_get_constraintdef(oid) FROM pg_constraint
        WHERE conrelid = 'public.llm_calls'::regclass ORDER BY 1,2
    """).splitlines()
    print("Actual ledger constraints:\n" + "\n".join(constraints), flush=True)
    check("catalog primary, independent replay key and project cascade",
          sorted(line for line in constraints if not line.startswith("c|")), [
              "f|FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE",
              "p|PRIMARY KEY (id)",
              "u|UNIQUE (project_id, call_id)",
          ])
    checks = [line for line in constraints if line.startswith("c|")]
    check("catalog check count", len(checks), 18)
    for fragments in (
        ("turn >= 0",), ("length(purpose) <= 80", "^[a-z]"),
        ("tier", "'fast'", "'strong'"), ("model", "{1,160}"), ("provider", "{1,160}"),
        ("shapes >= 0",), ("status", "'ok'", "'timeout'", "'guard_blocked'",
                           "'invalid_json'", "'length'", "'provider_error'"),
        ("http_status >= 100", "http_status <= 599"), ("prompt_tokens >= 0",),
        ("cached_tokens >= 0", "cached_tokens <= prompt_tokens"),
        ("completion_tokens >= 0",),
        ("reasoning_tokens >= 0", "reasoning_tokens <= completion_tokens"),
        ("cost_usd >=", "cost_usd <", "Infinity"), ("latency_ms >= 0",),
        ("finish_reason", "{1,64}"), ("finalized_at >= started_at",),
        ("'guard_blocked'", "provider IS NULL", "http_status IS NULL", "finish_reason IS NULL",
         "prompt_tokens = 0", "cached_tokens = 0", "completion_tokens = 0",
         "reasoning_tokens = 0", "cost_usd =", "IS TRUE"),
        ("http_status", "402", "403", "404", "'provider_error'"),
    ):
        check(f"catalog check {fragments[0]}", sum(all(f in line for f in fragments) for line in checks), 1)
    check("catalog project detail and time indexes", db.query("""
        SELECT indexdef FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'llm_calls'
            AND indexname IN ('llm_calls_project_started_idx','llm_calls_project_turn_idx')
        ORDER BY indexname
    """), "\n".join((
        "CREATE INDEX llm_calls_project_started_idx ON public.llm_calls USING btree (project_id, started_at, id)",
        "CREATE INDEX llm_calls_project_turn_idx ON public.llm_calls USING btree (project_id, run_id, turn)",
    )))
    check("forced RLS and canonical project policy, owner-only table ACL, non-bypass owner",
          db.query(f"""
        SELECT c.relowner = '{OWNER}'::regrole, c.relrowsecurity, c.relforcerowsecurity,
            NOT r.rolsuper AND NOT r.rolbypassrls,
            p.polcmd = '*' AND p.polpermissive AND p.polroles = ARRAY[0::oid]
                AND p.polwithcheck IS NULL AND pg_get_expr(p.polqual,p.polrelid) = (
                    SELECT pg_get_expr(polqual,polrelid) FROM pg_policy
                    WHERE polrelid = 'public.dashboards'::regclass AND polname = 'dashboards_scope'),
            NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl,acldefault('r',c.relowner)))
                        WHERE grantee <> c.relowner)
        FROM pg_class c JOIN pg_policy p ON p.polrelid = c.oid
            JOIN pg_roles r ON r.oid = c.relowner
        WHERE c.oid = 'public.llm_calls'::regclass
    """), "t|t|t|t|t|t")
    check("identity sequence owner and ACL", db.query(f"""
        SELECT c.relkind = 'S', c.relowner = '{OWNER}'::regrole,
            NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl,acldefault('S',c.relowner)))
                        WHERE grantee <> c.relowner)
        FROM pg_class c WHERE c.oid = pg_get_serial_sequence('public.llm_calls','id')::regclass
    """), "t|t|t")
    check("seven runtime roles have no table, column or sequence access", db.query(f"""
        SELECT r.rolname, NOT r.rolsuper AND NOT r.rolbypassrls,
            NOT has_table_privilege(r.oid,'public.llm_calls','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'),
            NOT has_any_column_privilege(r.oid,'public.llm_calls','SELECT,INSERT,UPDATE,REFERENCES'),
            NOT has_sequence_privilege(r.oid,'public.llm_calls_id_seq','USAGE,SELECT,UPDATE')
        FROM pg_roles r WHERE r.rolname IN ({','.join(literal(role) for role in RUNTIME_ROLES)})
        ORDER BY r.rolname
    """), "\n".join(f"{role}|t|t|t|t" for role in sorted(RUNTIME_ROLES)))


def reverse(db, pairs, last_sql):
    command = db.psql(OWNER, "bind_test") + ["-1"]
    for _, down in reversed(pairs):
        command += ["-f", ROOT / "db/migrations/postgres" / down.filename]
    subprocess.run([*command, "-c", last_sql], check=True, timeout=30)


def checksums(history_text):
    return [line.split("|")[:3] for line in history_text.splitlines()]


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
    full = runner["postgres_pairs"]()
    current = f"{MIGRATION}.up.sql"
    pairs = [pair for pair in full if pair[0].filename <= current]
    assert len(pairs) == 19 and pairs[-1][0].filename == current
    up, down = pairs[-1]
    url = db.url(OWNER, "bind_test")

    empty = stored_schema(db)
    runner["migrate_postgres"](url, pairs[:-1])
    seed(db)
    prior_rows, prior_schema, prior_history = base_rows(db), stored_schema(db), history(db)
    check("canonical predecessor count", len(prior_history.splitlines()), 18)
    runner["migrate_postgres"](url, pairs)
    upgraded, upgraded_history = stored_schema(db), history(db)
    check("upgrade keeps exact prior history", upgraded_history.rsplit("\n", 1)[0], prior_history)
    check("canonical component prefix count", len(upgraded_history.splitlines()), 19)
    check("component migration history checksum pair", checksums(upgraded_history)[-1],
          [current, up.sha256, down.sha256])
    check("upgrade keeps existing accounts and projects", base_rows(db), prior_rows)
    verify_catalog(db)
    verify_facts(db)
    saved = saved_rows(db)
    runner["migrate_postgres"](url, pairs)
    check("upgrade no-op replay keeps history, schema, base rows and ledger facts",
          (history(db), stored_schema(db), base_rows(db), saved_rows(db)),
          (upgraded_history, upgraded, prior_rows, saved))
    check_scratch(db)

    reverse(db, [pairs[-1]], f"DELETE FROM public.bind_schema_migrations WHERE filename = '{current}'")
    check("candidate down restores predecessor schema, history and rows",
          (stored_schema(db), history(db), base_rows(db)), (prior_schema, prior_history, prior_rows))
    runner["migrate_postgres"](url, pairs)
    check("candidate reapply restores schema and empty ledger",
          (stored_schema(db), saved_rows(db), base_rows(db)), (upgraded, ("", ""), prior_rows))
    check("candidate reapply restores original checksum pairs",
          checksums(history(db)), checksums(upgraded_history))
    reverse(db, pairs, "DROP TABLE public.bind_schema_migrations")
    check("all 19 prefix down migrations restore empty schema", stored_schema(db), empty)

    runner["migrate_postgres"](url, pairs)
    check("clean 19-pair prefix install matches upgraded schema", stored_schema(db), upgraded)
    clean_history = history(db)
    check("clean history matches upgrade checksum pairs",
          checksums(clean_history), checksums(upgraded_history))
    seed(db)
    verify_catalog(db)
    verify_facts(db)
    other = facts(db, 102)
    owner(db, "DELETE FROM public.projects WHERE id = 101")
    check("ordinary project deletion cascades all its call facts", facts(db, 101), [])
    check("other project's facts remain exact", facts(db, 102), other)
    check("ordinary project deletion leaves other project, organization and author", owner(db, """
        SELECT (SELECT count(*) FROM public.projects),
               (SELECT count(*) FROM public.organizations), (SELECT count(*) FROM public.users)
    """), "1|1|1")
    remaining = saved_rows(db)
    runner["migrate_postgres"](url, pairs)
    check("clean replay keeps schema, history, and remaining facts",
          (stored_schema(db), history(db), saved_rows(db)), (upgraded, clean_history, remaining))

    # Keep this component's historical prefix stable when later migrations
    # arrive. Also exercise the actual full canonical set rather than silently
    # reporting the prefix as the complete current migration history.
    if len(full) > len(pairs):
        reverse(db, pairs, "DROP TABLE public.bind_schema_migrations")
        check("empty schema before full canonical install", stored_schema(db), empty)
        runner["migrate_postgres"](url, full)
        full_schema, full_history = stored_schema(db), history(db)
        check("full canonical history count", len(full_history.splitlines()), len(full))
        runner["migrate_postgres"](url, full)
        check("full canonical no-op replay", (stored_schema(db), history(db)), (full_schema, full_history))
        reverse(db, full, "DROP TABLE public.bind_schema_migrations")
        check("full canonical reversal restores empty schema", stored_schema(db), empty)
        runner["migrate_postgres"](url, full)
        check("full canonical reapply restores schema and checksum pairs",
              (stored_schema(db), checksums(history(db))), (full_schema, checksums(full_history)))
    else:
        check("actual full canonical set equals qualified 19-pair prefix", len(full), 19)
    check_scratch(db)
    print("PASS finalized LLM call storage only; no admission or provider dispatch tested", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diagnostics-dir", type=Path, required=True)
    args = parser.parse_args()
    args.diagnostics_dir.mkdir(parents=True, exist_ok=True)
    assert __debug__, "fixture assertions must be enabled"
    os.environ["LC_ALL"] = "C"
    os.environ["TZ"] = "UTC"
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    with TemporaryDirectory(prefix="bind-llm-calls-") as work:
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
