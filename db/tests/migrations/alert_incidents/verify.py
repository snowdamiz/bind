#!/usr/bin/env python3
"""Ordinary storage-only incident fixture on a disposable PostgreSQL cluster."""

import argparse
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
RULES = runpy.run_path(str(HERE.parent / "alert_rules/verify.py"))
Postgres = RULES["Postgres"]
stored_schema = RULES["stored_schema"]
check = RULES["check"]
owner = RULES["owner"]
history = RULES["history"]
base_rows = RULES["base_rows"]
rule_rows = RULES["rows"]
reverse = RULES["reverse"]
check_scratch = RULES["check_scratch"]
OWNER, USER, PROJECT = (RULES[k] for k in ("OWNER", "USER", "PROJECT"))
RULE, VALIDATION = RULES["THRESHOLD"], RULES["MEASURED"]
GROUPED = RULE["id"]
PER_INSTANCE = "alr_InstanceFixture"
INCIDENT = "30000000-0000-0000-0000-000000000001"
OTHER = "30000000-0000-0000-0000-000000000002"
SILENCE = "40000000-0000-0000-0000-000000000001"
WINDOW = "40000000-0000-0000-0000-000000000002"
MIGRATION = "20261205061446_alert_incidents"
TABLES = ("alert_suppression_windows", "incident_events", "incident_instances", "incidents")


class CleanPostgres(Postgres):
    def __exit__(self, *_):
        print(self.run("pg_ctl", "-D", self.data, "-w", "-m", "fast", "stop"), flush=True)
        state = next(line for line in self.run("pg_controldata", self.data).splitlines()
                     if line.startswith("Database cluster state:"))
        check("cluster shut down cleanly", state.split(":", 1)[1].strip(), "shut down")
        check_scratch(self)


def append_rule(db, spec, expected=None):
    check(f"append fixture rule {spec['id']}", owner(db, RULES["append"](
        spec, VALIDATION, USER, expected)), str(1 if expected is None else expected + 1))


def seed(db):
    RULES["seed"](db)
    append_rule(db, RULE)
    append_rule(db, RULE | {"id": PER_INSTANCE, "incident_per": "instance"})


def counts(db):
    return owner(db, "SELECT " + ", ".join(f"(SELECT count(*) FROM public.{table})" for table in TABLES))


def rows(db):
    return owner(db, "; ".join(
        f"SELECT to_jsonb(t) FROM public.{table} t ORDER BY to_jsonb(t)::text"
        for table in TABLES))


def catalog(db):
    tables = ", ".join(f"'{table}'" for table in TABLES)
    check("canonical owner, forced scope RLS and no nonowner ACLs", db.query(f"""
        SELECT c.relname, c.relowner = '{OWNER}'::regrole, c.relrowsecurity, c.relforcerowsecurity,
            p.polcmd = '*' AND p.polpermissive AND p.polroles = ARRAY[0::oid]
                AND p.polwithcheck IS NULL
                AND pg_get_expr(p.polqual, p.polrelid) = (
                    SELECT pg_get_expr(polqual, polrelid) FROM pg_policy
                    WHERE polrelid = 'public.alert_rules'::regclass),
            NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl, acldefault('r', c.relowner)))
                        WHERE grantee <> c.relowner)
        FROM pg_class c JOIN pg_policy p ON p.polrelid = c.oid
        WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ({tables})
        ORDER BY c.relname
    """), "\n".join(f"{table}|t|t|t|t|t" for table in TABLES))
    for role in RULES["RUNTIME_ROLES"]:
        check(f"{role} catalog only: no grants or RLS bypass", db.query(f"""
            SELECT c.relname, NOT r.rolsuper AND NOT r.rolbypassrls,
                NOT has_table_privilege(r.oid,c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'),
                NOT has_any_column_privilege(r.oid,c.oid,'SELECT,INSERT,UPDATE,REFERENCES')
            FROM pg_class c CROSS JOIN pg_roles r
            WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ({tables})
                AND r.rolname = '{role}'
            ORDER BY c.relname
        """), "\n".join(f"{table}|t|t|t" for table in TABLES))
    constraints = db.query(f"""
        SELECT c.relname, k.contype, pg_get_constraintdef(k.oid)
        FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid
        WHERE c.relnamespace = 'public'::regnamespace
            AND c.relname IN ({tables}) AND k.contype IN ('c', 'f', 'p', 'u')
        ORDER BY 1, 2, 3
    """)
    print("Actual storage constraints:\n" + constraints, flush=True)
    check("scoped primary, unique and foreign keys",
          [line for line in constraints.splitlines() if "|c|" not in line], [
        "alert_suppression_windows|f|FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE",
        "alert_suppression_windows|p|PRIMARY KEY (project_id, id)",
        "incident_events|f|FOREIGN KEY (project_id, incident_id, rule_id) REFERENCES incidents(project_id, id, rule_id) ON DELETE CASCADE",
        "incident_events|f|FOREIGN KEY (project_id, rule_id, rule_version) REFERENCES alert_rule_versions(project_id, rule_id, version) DEFERRABLE INITIALLY DEFERRED",
        "incident_events|p|PRIMARY KEY (project_id, incident_id, sequence)",
        "incident_instances|f|FOREIGN KEY (project_id, incident_id) REFERENCES incidents(project_id, id) ON DELETE CASCADE",
        "incident_instances|p|PRIMARY KEY (project_id, incident_id, instance_key)",
        "incidents|f|FOREIGN KEY (project_id, rule_id, rule_version) REFERENCES alert_rule_versions(project_id, rule_id, version) ON DELETE CASCADE",
        "incidents|p|PRIMARY KEY (project_id, id)",
        "incidents|u|UNIQUE (project_id, id, rule_id)",
    ])
    check("open fingerprint uniqueness including rule-wide NULL", db.query("""
        SELECT i.indisunique, i.indnullsnotdistinct, pg_get_expr(i.indpred, i.indrelid),
               pg_get_indexdef(i.indexrelid)
        FROM pg_index i WHERE i.indexrelid = 'public.incidents_open_fingerprint'::regclass
    """), "t|t|(resolved_at IS NULL)|CREATE UNIQUE INDEX incidents_open_fingerprint ON public.incidents USING btree (project_id, rule_id, fingerprint_instance) NULLS NOT DISTINCT WHERE (resolved_at IS NULL)")


def lifecycle(db):
    # These are facts written by a stand-in fixture, not decisions made by an evaluator.
    owner(db, f"""
        INSERT INTO public.alert_suppression_windows
            (project_id,id,kind,matcher,reason,starts_at,ends_at,created_by)
        VALUES ({PROJECT},'{SILENCE}','silence','{{"rule_ids":["{GROUPED}"]}}','Fixture rollout',
            '2026-12-05 10:00Z','2026-12-05 11:00Z','{USER}');
        INSERT INTO public.alert_suppression_windows
            (project_id,id,kind,matcher,weekday,start_time,duration_minutes,time_zone,created_by)
        VALUES ({PROJECT},'{WINDOW}','maintenance','{{"labels":{{"env":"production","service":"checkout","event_type":"checkout"}}}}',
            6,'10:15',90,'America/New_York','{USER}');
        INSERT INTO public.incidents
            (project_id,id,rule_id,rule_version,severity,opening_value,peak_value,opened_at,firing_since,was_silenced,event_count)
        VALUES ({PROJECT},'{INCIDENT}','{GROUPED}',1,'critical',801.25,801.25,
            '2026-12-05 10:05Z','2026-12-05 10:05Z',true,1);
        INSERT INTO public.incident_instances (project_id,incident_id,instance_key,labels,firing)
        VALUES ({PROJECT},'{INCIDENT}','checkout','{{"env":"production","service":"checkout"}}',true);
        INSERT INTO public.incident_events
            (project_id,incident_id,sequence,kind,occurred_at,rule_id,rule_version,instance_key,labels,value,window_id)
        VALUES ({PROJECT},'{INCIDENT}',1,'firing','2026-12-05 10:05Z','{GROUPED}',1,'checkout',
            '{{"env":"production","service":"checkout"}}',801.25,'{SILENCE}');
    """)
    check("rule silence and label maintenance raw schedule facts", owner(db, """
        SELECT kind, matcher->'rule_ids', matcher->'labels', reason,
            starts_at AT TIME ZONE 'UTC', ends_at AT TIME ZONE 'UTC',
            weekday,start_time,duration_minutes,time_zone,created_by, created_at IS NOT NULL
        FROM public.alert_suppression_windows ORDER BY kind DESC
    """), f'silence|["{GROUPED}"]||Fixture rollout|2026-12-05 10:00:00|2026-12-05 11:00:00|||||{USER}|t\n'
           f'maintenance||{{"env": "production", "service": "checkout", "event_type": "checkout"}}||||6|10:15:00|90|America/New_York|{USER}|t')
    check("silenced firing exists in both incident and history", owner(db, f"""
        SELECT i.opening_value,i.peak_value,i.was_silenced,i.resolved_at IS NULL,e.kind,e.value,e.window_id
        FROM public.incidents i JOIN public.incident_events e ON (i.project_id,i.id)=(e.project_id,e.incident_id)
        WHERE i.id='{INCIDENT}'
    """), f"801.25|801.25|t|t|firing|801.25|{SILENCE}")

    append_rule(db, RULE | {"name": "Fixture edited rule"}, 1)
    owner(db, f"""
        INSERT INTO public.incident_instances (project_id,incident_id,instance_key,labels,firing)
        VALUES ({PROJECT},'{INCIDENT}','payments','{{"env":"production","service":"payments"}}',true);
        UPDATE public.incidents SET peak_value=912.50,event_count=2 WHERE id='{INCIDENT}';
        INSERT INTO public.incident_events
            (project_id,incident_id,sequence,kind,occurred_at,rule_id,rule_version,instance_key,labels,value)
        VALUES ({PROJECT},'{INCIDENT}',2,'instance_firing','2026-12-05 10:06Z','{GROUPED}',2,'payments',
            '{{"env":"production","service":"payments"}}',912.50);
        UPDATE public.incidents SET acknowledged_at='2026-12-05 10:07Z',acknowledged_by='{USER}',event_count=3
        WHERE id='{INCIDENT}';
        INSERT INTO public.incident_events (project_id,incident_id,sequence,kind,occurred_at,rule_id,actor_user_id)
        VALUES ({PROJECT},'{INCIDENT}',3,'acknowledged','2026-12-05 10:07Z','{GROUPED}','{USER}');
    """)
    check("acknowledgement is stored independently of open state", owner(db, f"""
        SELECT acknowledged_at AT TIME ZONE 'UTC',acknowledged_by,resolved_at IS NULL, event_count
        FROM public.incidents WHERE id='{INCIDENT}'
    """), f"2026-12-05 10:07:00|{USER}|t|3")
    check("opening rule stays pinned while new events reference actual edited version", owner(db, f"""
        SELECT i.rule_version,r.head_version,v.spec->>'name',e.rule_version,ev.spec->>'name'
        FROM public.incidents i
        JOIN public.alert_rules r ON (i.project_id,i.rule_id)=(r.project_id,r.id)
        JOIN public.alert_rule_versions v ON (i.project_id,i.rule_id,i.rule_version)=(v.project_id,v.rule_id,v.version)
        JOIN public.incident_events e ON (i.project_id,i.id)=(e.project_id,e.incident_id) AND e.sequence=2
        JOIN public.alert_rule_versions ev ON (e.project_id,e.rule_id,e.rule_version)=(ev.project_id,ev.rule_id,ev.version)
        WHERE i.id='{INCIDENT}'
    """), f"1|2|{RULE['name']}|2|Fixture edited rule")
    check("grouped incident keeps both instance keys and labels", owner(db, f"""
        SELECT instance_key,labels->>'service',firing FROM public.incident_instances
        WHERE incident_id='{INCIDENT}' ORDER BY instance_key
    """), "checkout|checkout|t\npayments|payments|t")

    owner(db, f"""
        UPDATE public.incident_instances SET firing=false WHERE incident_id='{INCIDENT}';
        UPDATE public.incidents SET resolved_at='2026-12-05 10:15Z',event_count=5 WHERE id='{INCIDENT}';
        INSERT INTO public.incident_events
            (project_id,incident_id,sequence,kind,occurred_at,rule_id,rule_version,instance_key,value)
        VALUES ({PROJECT},'{INCIDENT}',4,'instance_resolved','2026-12-05 10:14Z','{GROUPED}',2,'checkout',690),
               ({PROJECT},'{INCIDENT}',5,'resolved','2026-12-05 10:15Z','{GROUPED}',2,'payments',680);
    """)
    check("resolved incident keeps acknowledgement, opening and peak values", owner(db, f"""
        SELECT opened_at AT TIME ZONE 'UTC',firing_since AT TIME ZONE 'UTC',resolved_at AT TIME ZONE 'UTC',
               opening_value,peak_value,acknowledged_by,event_count
        FROM public.incidents WHERE id='{INCIDENT}'
    """), f"2026-12-05 10:05:00|2026-12-05 10:05:00|2026-12-05 10:15:00|801.25|912.50|{USER}|5")

    owner(db, f"""
        UPDATE public.incidents SET resolved_at=NULL,firing_since='2026-12-05 10:20Z',flaps=1,
            acknowledged_at=NULL,acknowledged_by=NULL,event_count=6 WHERE id='{INCIDENT}';
        UPDATE public.incident_instances SET firing=true WHERE incident_id='{INCIDENT}' AND instance_key='checkout';
        INSERT INTO public.incident_events
            (project_id,incident_id,sequence,kind,occurred_at,rule_id,rule_version,instance_key,value,window_id)
        VALUES ({PROJECT},'{INCIDENT}',6,'reopened','2026-12-05 10:20Z','{GROUPED}',2,'checkout',850,'{SILENCE}');

        INSERT INTO public.incidents
            (project_id,id,rule_id,rule_version,fingerprint_instance,severity,opening_value,peak_value,opened_at,
             firing_since,was_silenced,event_count)
        VALUES ({PROJECT},'{OTHER}','{PER_INSTANCE}',1,'checkout','critical',810,810,
            '2026-12-05 15:20Z','2026-12-05 15:20Z',true,1);
        INSERT INTO public.incident_instances (project_id,incident_id,instance_key,labels,firing)
        VALUES ({PROJECT},'{OTHER}','checkout','{{"env":"production","service":"checkout","event_type":"checkout"}}',true);
        INSERT INTO public.incident_events
            (project_id,incident_id,sequence,kind,occurred_at,rule_id,rule_version,instance_key,labels,value,window_id)
        VALUES ({PROJECT},'{OTHER}',1,'firing','2026-12-05 15:20Z','{PER_INSTANCE}',1,'checkout',
            '{{"env":"production","service":"checkout","event_type":"checkout"}}',810,'{WINDOW}');
        DELETE FROM public.alert_suppression_windows WHERE id='{SILENCE}';
    """)
    check("reopen keeps incident identity and history but clears current acknowledgement", owner(db, f"""
        SELECT fingerprint_instance IS NULL,resolved_at IS NULL,flaps,acknowledged_by IS NULL,
            acknowledged_at IS NULL,was_silenced,event_count,firing_since AT TIME ZONE 'UTC'
        FROM public.incidents WHERE id='{INCIDENT}'
    """), "t|t|1|t|t|t|6|2026-12-05 10:20:00")
    check("all ordered history, exact values, rule versions, acknowledgement and deleted-window match",
          owner(db, f"""
        SELECT sequence,kind,occurred_at AT TIME ZONE 'UTC',rule_version,instance_key,value,actor_user_id,window_id
        FROM public.incident_events WHERE incident_id='{INCIDENT}' ORDER BY sequence
    """), "\n".join((
        f"1|firing|2026-12-05 10:05:00|1|checkout|801.25||{SILENCE}",
        "2|instance_firing|2026-12-05 10:06:00|2|payments|912.50||",
        f"3|acknowledged|2026-12-05 10:07:00||||{USER}|",
        "4|instance_resolved|2026-12-05 10:14:00|2|checkout|690||",
        "5|resolved|2026-12-05 10:15:00|2|payments|680||",
        f"6|reopened|2026-12-05 10:20:00|2|checkout|850||{SILENCE}",
    )))
    check("per-instance fingerprint and recorded weekly-window match", owner(db, f"""
        SELECT i.fingerprint_instance,i.was_silenced,e.window_id,e.labels->>'event_type',w.time_zone
        FROM public.incidents i JOIN public.incident_events e ON (i.project_id,i.id)=(e.project_id,e.incident_id)
        JOIN public.alert_suppression_windows w ON (e.project_id,e.window_id)=(w.project_id,w.id)
        WHERE i.id='{OTHER}'
    """), f"checkout|t|{WINDOW}|checkout|America/New_York")
    check("fixture rows", counts(db), "1|7|3|2")


def verify(db):
    print(db.query("SELECT version()", database="postgres"), flush=True)
    check("private Unix socket, no TCP and C locale", db.query("""
        SELECT current_setting('listen_addresses') = '', inet_server_addr() IS NULL,
               datcollate, datctype FROM pg_database WHERE datname=current_database()
    """, database="postgres"), "t|t|C|C")
    roles = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=roles.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    current = f"{MIGRATION}.up.sql"
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= current]
    check("exact canonical sequence", (len(pairs), pairs[-2][0].filename, pairs[-1][0].filename),
          (15, "20261205031424_alert_rules.up.sql", current))
    up, down = pairs[-1]
    url = db.url(OWNER, "bind_test")

    empty = stored_schema(db)
    runner["migrate_postgres"](url, pairs[:-1])
    seed(db)
    prior_schema, prior_history, prior_base, prior_rules = (
        stored_schema(db), history(db), base_rows(db), rule_rows(db))
    check("canonical predecessor count", len(prior_history.splitlines()), 14)
    runner["migrate_postgres"](url, pairs)
    upgraded_schema, upgraded_history = stored_schema(db), history(db)
    check("upgrade leaves predecessor history and rows unchanged",
          (upgraded_history.rsplit("\n", 1)[0], base_rows(db), rule_rows(db)),
          (prior_history, prior_base, prior_rules))
    check("candidate recorded checksum pair", upgraded_history.splitlines()[-1].split("|")[:3],
          [current, up.sha256, down.sha256])
    catalog(db)
    lifecycle(db)
    saved_rows, saved_rules = rows(db), rule_rows(db)
    runner["migrate_postgres"](url, pairs)
    check("upgrade replay preserves schema, full rows and timestamps",
          (stored_schema(db), history(db), rows(db), rule_rows(db)),
          (upgraded_schema, upgraded_history, saved_rows, saved_rules))
    check_scratch(db)

    reverse(db, [pairs[-1]], f"DELETE FROM public.bind_schema_migrations WHERE filename='{current}'")
    check("candidate reversal restores predecessor schema/history and retains existing rows",
          (stored_schema(db), history(db), base_rows(db), rule_rows(db)),
          (prior_schema, prior_history, prior_base, saved_rules))
    runner["migrate_postgres"](url, pairs)
    check("candidate reapply restores empty storage and preserves predecessor rows",
          (stored_schema(db), counts(db), rule_rows(db)), (upgraded_schema, "0|0|0|0", saved_rules))
    reverse(db, pairs, "DROP TABLE public.bind_schema_migrations")
    check("all 15 down migrations restore empty schema", stored_schema(db), empty)

    runner["migrate_postgres"](url, pairs)
    check("clean all-up matches upgraded schema", stored_schema(db), upgraded_schema)
    clean_history = history(db)
    check("clean all-up matches all checksum pairs",
          [line.split("|")[:3] for line in clean_history.splitlines()],
          [line.split("|")[:3] for line in upgraded_history.splitlines()])
    seed(db)
    catalog(db)
    lifecycle(db)
    clean_rows, clean_rules = rows(db), rule_rows(db)
    runner["migrate_postgres"](url, pairs)
    check("clean replay preserves schema, full rows and timestamps",
          (stored_schema(db), history(db), rows(db), rule_rows(db)),
          (upgraded_schema, clean_history, clean_rows, clean_rules))
    check_scratch(db)
    owner(db, f"DELETE FROM public.projects WHERE id={PROJECT}")
    check("ordinary project removal cascades scoped storage", (counts(db), rule_rows(db)), ("0|0|0|0", ""))
    check("project removal preserves organization and author",
          owner(db, "SELECT (SELECT count(*) FROM public.organizations),(SELECT count(*) FROM public.users)"), "1|1")
    print("PASS incident storage only; no evaluator, authorization, schedule matching or notification tested", flush=True)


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
    with TemporaryDirectory(prefix="bind-i-", dir="/tmp") as work:
        empty_config = Path(work) / "empty-config"
        empty_config.touch(mode=0o600)
        os.environ["PGPASSFILE"] = str(empty_config)
        os.environ["PGSERVICEFILE"] = str(empty_config)
        assert shutil.disk_usage(work).free >= 12 * 1024**3
        try:
            with CleanPostgres(work) as db:
                verify(db)
        finally:
            log = Path(work) / "postgres.log"
            if log.exists():
                shutil.copyfile(log, args.diagnostics_dir / "postgres.log")
    check("owned temporary cluster removed", Path(work).exists(), False)


if __name__ == "__main__":
    main()
