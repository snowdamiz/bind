#!/usr/bin/env python3
"""Check the fenced loader finish and starter rule definitions on disposable PostgreSQL."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATION = ROOT / "db/migrations/postgres/20261127081800_alert_starters.up.sql"
FINISH = runpy.run_path(str(ROOT / "db/tests/migrations/load_finish/verify.py"))
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
TARGET = FINISH["LIVE_TARGET"]
OWNER = "10000000-0000-0000-0000-000000000001"
ORG = "00000000-0000-0000-0000-000000000001"


def build(work):
    package = work / "mesh"
    (package / "alerts").mkdir(parents=True)
    shutil.copyfile(HERE / "starter/main.mpl.fixture", package / "main.mpl")
    shutil.copyfile(HERE.parent / "spec.mpl", package / "alerts/spec.mpl")
    dependencies = {
        "bind-record": ROOT / "lib/record",
        "bind-query": ROOT / "lib/query",
        "bind-alert-evaluator": ROOT / "services/worker/alerts",
    }
    (package / "mesh.toml").write_text(
        '[package]\nname = "alert-starter-fixture"\nversion = "0.1.0"\n[dependencies]\n'
        + "".join(f"{name} = {{ path = {json.dumps(str(path))} }}\n" for name, path in dependencies.items())
    )
    binary = work / "verify-starters"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=120)
    return binary


def prepare_finish(db, shard, project):
    loader, sql_json = FINISH["loader"], FINISH["sql_json"]
    flush = FINISH["register"](db, shard, "fixture")
    spec = FINISH["segment"]("fixture", 1, flush, 1)
    assert loader(db, f"acquire_lease({shard}, 'first', 120000)") == "1"
    retention = sql_json({str(project): 30})
    first = int(loader(db, f"pin_unit({shard}, 1, 7, {retention}, {sql_json([spec])})"))
    inventory = sql_json([[first, 0, project, f"first-{shard}", 1]])
    planned = sql_json([[first, 0, 0, flush, f"log-{shard}", None]])
    loader(db, f"select_unit_batches({shard}, 1, {first}, {inventory})")
    loader(db, f"prepare_unit({shard}, 1, {first}, '{TARGET}', {planned}, '[0,0,0,0,0]')")
    assert FINISH["request_write"](db, shard, 1, "first") == "f"
    FINISH["mark"](db, shard, first, 1, TARGET, "first", "logs")
    evidence = FINISH["evidence"]([[200, False]], [FINISH["counters"](project, 1)])
    return FINISH["finish_sql"](shard, 1, first, TARGET, {str(first): evidence})


def setup(db):
    DATABASE["bootstrap"](db, through=MIGRATION.name.removesuffix(".up.sql"))
    down = MIGRATION.with_name(MIGRATION.name.replace(".up.", ".down."))
    migrate = [*db.psql("bind_migrator", "bind_test"), "-1", "-f"]
    subprocess.run([*migrate, down], check=True, timeout=20)
    db.query(f"""
        INSERT INTO projects (org_id, slug, name) VALUES
          ('00000000-0000-0000-0000-000000000002', 'deleted', 'Deleted'),
          ('{ORG}', 'historical', 'Historical');
        INSERT INTO loader_raw_project_states VALUES (1, false), (2, false), (3, false), (4, false);
        INSERT INTO users (id) VALUES ('{OWNER}');
        INSERT INTO memberships (org_id, user_id, role) VALUES ('{ORG}', '{OWNER}', 'owner');
        INSERT INTO identities (provider, subject, user_id, email, email_verified)
          VALUES ('email', 'fixture-owner', '{OWNER}', 'owner@bind.example', true);
        INSERT INTO loader_shards (shard_id) SELECT generate_series(1, 6);
        INSERT INTO loader_write_targets
          (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
           reader_user, writer_user, qualification, frozen)
        VALUES ('{TARGET}', 'http://127.0.0.1:1', '{TARGET}', 'bind', 'fixture', '/logs', '/events',
                'reader', 'writer', 'disposable PostgreSQL fixture', false);
        INSERT INTO loader_write_shards SELECT shard_id, '{TARGET}'::uuid FROM loader_shards;
        INSERT INTO alert_rules VALUES (1, 'alr_Custom', 1);
        INSERT INTO alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
        VALUES (1, 'alr_Custom', 1,
                '{{"id":"alr_Custom","spec_version":1,"type":"drift","ownership":{{"origin":"user"}}}}',
                '{{"execution":"not_applicable"}}', '{OWNER}');
    """)
    assert db.query(prepare_finish(db, 4, 4), "bind_loader") == "1|0"
    subprocess.run([*migrate, MIGRATION], check=True, timeout=20)


def rules(db):
    return json.loads(db.query("""
        SELECT coalesce(jsonb_agg(to_jsonb(rule_version) ORDER BY rule_id, version), '[]')
        FROM alert_rule_versions AS rule_version WHERE rule_id <> 'alr_Custom'
    """))


def verify(db, binary):
    first, concurrent = (prepare_finish(db, shard, 1) for shard in (1, 2))
    assert rules(db) == []
    db.query("UPDATE loader_units SET first_finished_at = now()", "bind_loader", error="42501")
    db.query(f"BEGIN; {first}; SELECT 1/0; COMMIT", "bind_loader", error="22012")
    assert rules(db) == [] and db.query("SELECT count(*) FROM alert_starter_provisions") == "0"
    assert db.race(first, concurrent) == (["1|0"], "1|0")
    versions = rules(db)
    assert len(versions) == 2
    assert all(row["project_id"] == 1 and row["version"] == 1 and row["actor_user_id"] is None for row in versions)
    assert db.query("SELECT count(*) FROM audit_log WHERE actor_type = 'system' AND action = 'alert_rule.create'") == "2"
    assert db.query("SELECT count(*) FROM alert_rule_versions WHERE rule_id = 'alr_Custom'") == "1"
    original = {row["spec"]["type"]: row["spec"] for row in versions}
    assert set(original) == {"anomaly", "ingestion_stopped"}
    assert all(spec["enabled"] and spec["channels"] == [] and spec["ownership"]["origin"] == "system"
               for spec in original.values())
    assert original["ingestion_stopped"]["query"] == {
        "builtin": "log_count", "scope": {"env": "production"}, "group_by": ["env", "service"]
    }
    assert original["anomaly"]["query"] == {"builtin": "error_rate", "group_by": ["service"]}
    assert original["anomaly"]["min_delta"] == 2 and original["anomaly"]["direction"] == "up"
    result = subprocess.check_output([binary], text=True, timeout=10,
                                     env={**os.environ, "ALERT_STARTER_FIXTURE_PG": db.url("bind_worker", "bind_test")})
    assert [json.loads(line) for line in result.splitlines()] == [original[kind] for kind in sorted(original)]
    routes = json.loads(db.query(DATABASE["scoped"]("""
        SELECT notification_channel_select(1, spec->>'severity', spec->'channels')
        FROM alert_rule_versions WHERE actor_user_id IS NULL LIMIT 1
    """), "bind_worker"))
    target, = routes["targets"]
    assert routes["status"] == "selected" and target["transport"] == "email"
    assert target["channel_id"].startswith("chn_owner_")
    assert db.query("SELECT count(*) FROM notification_outbox") == "0"
    print("PASS two canonical starter definitions, API and worker decoding, owner email fallback, concurrent first finishes and rollback")

    anomaly, stopped = (original[kind]["id"] for kind in ("anomaly", "ingestion_stopped"))
    publish = DATABASE["scoped"](f"""
        SET LOCAL bind.user_id = '{OWNER}';
        SELECT alert_publish_rule(1, '{anomaly}', 1, spec || '{{"enabled":false,"name":"Edited"}}',
          '{{"execution":"measured","source":"rollup"}}', '{OWNER}', registry_epoch, deletion_epoch)
        FROM alert_rule_versions CROSS JOIN dashboard_save_basis(1) WHERE rule_id = '{anomaly}';
        SELECT alert_publish_rule(1, '{stopped}', 1, NULL, NULL, '{OWNER}', registry_epoch, deletion_epoch)
        FROM dashboard_save_basis(1)
    """)
    assert db.query(publish, "bind_api") == "2\n2"
    edited = rules(db)
    assert len(edited) == 4
    assert db.query(first, "bind_loader") == "1|0"
    assert db.query(concurrent, "bind_loader") == "1|0"
    assert db.query(prepare_finish(db, 5, 1), "bind_loader") == "1|0"
    assert db.query(prepare_finish(db, 6, 4), "bind_loader") == "1|0"
    assert rules(db) == edited

    pending = prepare_finish(db, 3, 3)
    delete = DATABASE["scoped"]("""
        SELECT deletion_append_request(3, '20000000-0000-0000-0000-000000000001', '{"kind":"project"}')
    """, project=3, org=2)
    # Hold the tombstone while the finish presents a stale non-deleted position.
    assert db.race(delete, pending, first_role="bind_worker") == (["1"], "1|0")
    assert rules(db) == edited
    assert db.query("SELECT project_id FROM alert_starter_provisions") == "1"
    db.query("DELETE FROM projects WHERE id = 1")
    assert rules(db) == [] and db.query("SELECT count(*) FROM alert_starter_provisions") == "0"
    print("PASS subsequent records and replay preserve edits and tombstones, untouched and historical tenants are excluded, and deletion fences provisioning")


def main():
    with TemporaryDirectory(prefix="bind-alert-starters-") as directory:
        work = Path(directory)
        binary = build(work)
        with FINISH["PG_FIXTURE"](work) as db:
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            setup(db)
            verify(db, binary)


if __name__ == "__main__":
    main()
