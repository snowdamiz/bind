#!/usr/bin/env python3
"""Exercise first-events admission through Mesh and the disposable PostgreSQL authorities."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
LOAD = runpy.run_path(str(ROOT / "db/tests/migrations/load_finish/verify.py"))
RUNS = runpy.run_path(str(HERE.parent.parent / "runs/tests/verify.py"))
MIGRATION = "20261127085325_dashboard_first_events"
LIVE_TARGET = LOAD["LIVE_TARGET"]
RESTORED_TARGET = LOAD["RESTORED_TARGET"]
sql_json, scoped = LOAD["sql_json"], DATABASE["scoped"]
key, org, OWNER = RUNS["key"], RUNS["org"], RUNS["OWNER"]


class Gate:
    def __init__(self, db, binary):
        self.db, self.binary = db, binary

    def admit(self, project, number=1, **overrides):
        env = dict(DB=self.db.url("bind_worker", "bind_test"), PROJECT=str(project),
                   ORG=org(project), RUN=key(number)) | overrides
        result = subprocess.run([self.binary], env=os.environ | env, capture_output=True, text=True, timeout=12)
        assert result.returncode == 0, (result.stdout, result.stderr)
        return json.loads(result.stdout)

    def expect(self, status, project, number=1, **overrides):
        value = self.admit(project, number, **overrides)
        assert value["status"] == status, (status, project, number, value)
        if status not in ("admitted", "replay"):
            assert value == {"status": status}, value
        return value

    def publish(self, project, stem, *, live=True, status="active"):
        self.db.query(f"""
            INSERT INTO registry_event_types (project_id, id, name)
            VALUES ({project}, 'evt_{stem}', '{stem}');
            INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
            VALUES ({project}, 'tpl_{stem}', 'evt_{stem}', '{status}', '{{"kind":"mined"}}', '{{"kind":"text"}}');
            INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec, published_at)
            VALUES ({project}, 'tpl_{stem}', 'evt_{stem}', 1,
                '{{"template":"tpl_{stem}","version":1,"origin":"user","status":"{status}",
                  "match":{{}},"fields":[],"tests":[]}}', clock_timestamp());
        """)
        if live:
            self.db.query(f"""
                WITH publication AS (
                    INSERT INTO registry_project_snapshots (project_id, bundle)
                    VALUES ({project}, '{{}}') RETURNING snapshot_version
                )
                INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
                SELECT {project}, 'tpl_{stem}', 1, snapshot_version FROM publication
            """)

    def prepare(self, shard, batches, *, raw=False):
        # Pin with the loader role and use the same batch and manifest admission as the loader.
        gateway = f"first-events-{shard}"
        flush = LOAD["register"](self.db, shard, gateway)
        assert LOAD["loader"](self.db, f"acquire_lease({shard}, 'first', 120000)") == "1"
        projects = sorted({project for project, _, _ in batches})
        total = sum(logs for _, logs, _ in batches)
        pin = "raw" if raw else "registry"
        release_keys = "" if raw else ", '[]'"
        segments = sql_json([LOAD["segment"](gateway, 1, flush, total)])
        first = int(LOAD["loader"](self.db,
            f"pin_{pin}_unit({shard}, 1, {sql_json([str(p) for p in projects])}, {segments}{release_keys})"))
        rows, inventory, counters = [], [], []
        for position, (project, logs, events) in enumerate(batches):
            inventory.append([first, position, project, f"batch-{shard}-{position}", logs])
            counters.append(LOAD["counters"](project, 1))
            event_payload = None
            if events:
                template = "tpl_A" if project < 3 else "tpl_Sample"
                event_payload = self.db.query(f"""
                    SELECT jsonb_build_object('template_id', tpl.storage_id, 'event_id', evt.storage_id,
                                              'parser_version', 1, 'edge', 0)
                    FROM registry_templates AS tpl
                    JOIN registry_event_types AS evt ON (evt.project_id, evt.id) = (tpl.project_id, tpl.event_type_id)
                    WHERE (tpl.project_id, tpl.id) = ({project}, '{template}')
                """)
                assert event_payload, project
            for index in range(logs):
                event = event_payload if index < events else None
                rows.append([first, len(rows), position, flush, "{}", event])
        LOAD["loader"](self.db, f"select_unit_batches({shard}, 1, {first}, {sql_json(inventory)})")
        assert LOAD["loader"](self.db,
            f"prepare_unit({shard}, 1, {first}, '{LIVE_TARGET}', {sql_json(rows)}, '[0,0,0,0,0]')") == ""
        evidence = {str(first): LOAD["evidence"]([[200, False]] * total, counters)}
        assert LOAD["request_write"](self.db, shard, 1, "first") == "f"
        return (shard, first, evidence, sum(events for _, _, events in batches))

    def finish(self, unit, target=LIVE_TARGET, *, replay=False):
        shard, first, evidence, events = unit
        for table in ("logs", "events") if events else ("logs",):
            LOAD["mark"](self.db, shard, first, 1, target, "first", table)
        assert LOAD["request_write"](self.db, shard, 1, "first") == "t"
        sql = LOAD["finish_sql"](shard, 1, first, target, None if replay else evidence)
        self.db.query(sql, role="bind_loader")
        return self.first_ns(unit)

    def first_ns(self, unit, minutes=None):
        shard, first, _, _ = unit
        predicate = f"(shard_id, first_ordinal) = ({shard}, {first})"
        if minutes is not None:
            self.db.query(f"""
                UPDATE loader_units SET first_finished_at = clock_timestamp() - interval '{minutes} minutes'
                WHERE {predicate}
            """)
        return int(self.db.query(f"""
            SELECT (extract(epoch FROM first_finished_at) * 1000000000)::bigint
            FROM loader_units WHERE {predicate}
        """))

    def assert_no_runs(self):
        assert self.db.query("SELECT count(*) FROM dashboard_runs") == "0"


def verify_thresholds(gate):
    for project in (1, 2):
        gate.publish(project, "Second")
        gate.publish(project, "Unpublished", live=False)
        gate.publish(project, "Retired", status="retired")
    mixed = gate.prepare(1, [(1, 401, 199), (2, 205, 205)])
    gate.expect("not_due", 1)
    gate.expect("not_due", 2)
    gate.assert_no_runs()
    first = gate.finish(mixed)
    gate.expect("not_due", 1)
    gate.expect("not_due", 2)
    gate.publish(1, "Third", status="provisional")
    gate.expect("not_due", 1)
    gate.expect("scope_denied", 2, ORG=org(1))
    gate.assert_no_runs()

    next_unit = gate.prepare(2, [(1, 1, 1)])
    gate.expect("not_due", 1)
    gate.finish(next_unit)
    assert gate.expect("admitted", 1) == {
        "status": "admitted", "first_event_ns": first, "published_event_types": 3, "total_events": 200
    }
    gate.publish(2, "Third")
    gate.publish(2, "Fourth")
    with ThreadPoolExecutor(max_workers=2) as executor:
        attempts = [executor.submit(gate.admit, 2) for _ in range(2)]
        result = [attempt.result() for attempt in attempts]
    assert sorted(row.pop("status") for row in result) == ["admitted", "replay"]
    assert result == [{"first_event_ns": first, "published_event_types": 3, "total_events": 200}] * 2
    gate.expect("already_triggered", 2, 2)
    assert gate.db.query("SELECT project_id, count(*) FROM dashboard_runs GROUP BY 1 ORDER BY 1") == "1|1\n2|1"
    print("PASS prepared versus settled, distinct live parser types, tenant membership, thresholds and concurrent replay")


def verify_grace(gate):
    raw = gate.prepare(3, [(3, 205, 0)], raw=True)
    gate.finish(raw)
    gate.first_ns(raw, minutes=30)
    gate.expect("not_due", 3)

    gate.publish(4, "Sample")
    unit = gate.prepare(4, [(4, 1, 1)])
    gate.finish(unit)
    gate.first_ns(unit, minutes=9)
    gate.expect("not_due", 4)
    first = gate.first_ns(unit, minutes=11)
    LOAD["reset_for_restore"](gate.db, 4, unit[1])
    gate.expect("not_due", 4)
    assert LOAD["request_write"](gate.db, 4, 1, "first") == "f"
    assert gate.finish(unit, RESTORED_TARGET, replay=True) == first
    admitted = gate.expect("admitted", 4)
    assert admitted == {
        "status": "admitted", "first_event_ns": first, "published_event_types": 1, "total_events": 1
    }
    gate.publish(4, "Later")
    gate.finish(gate.prepare(5, [(4, 4, 4)]))
    assert gate.expect("replay", 4) == admitted | {"status": "replay"}
    print("PASS raw logs stay unready, 10-minute grace and restore keep the first structured finish")


def verify_deletion(gate):
    db = gate.db
    gate.publish(5, "Sample")
    unit = gate.prepare(6, [(5, 1, 1)])
    gate.finish(unit)
    gate.first_ns(unit, minutes=11)
    tombstone = scoped(f"""
        SELECT outcome FROM public.deletion_submit_project(5, '{OWNER}',
            floor(extract(epoch FROM clock_timestamp()))::bigint, '{{"request_id":"{key(41)}"}}',
            NULL, NULL)
    """, project=5)
    probe = scoped(f"SELECT status FROM public.dashboard_admit_first_events(5, '{key(1)}')", project=5)
    assert db.race(tombstone, probe, first_role="bind_api", second_role="bind_worker") == (
        ["accepted"], "deletion_changed")
    gate.expect("deletion_changed", 5)
    assert db.query("SELECT count(*) FROM dashboard_runs WHERE project_id = 5") == "0"

    for stem in ("Sample", "Second", "Third"):
        gate.publish(6, stem)
    unit = gate.prepare(7, [(6, 200, 200)])
    gate.finish(unit)
    rec_seq = unit[1] * 16777216
    db.query(scoped(f"""
        SELECT public.deletion_append_request(6, '{key(42)}', '{{"kind":"record_ids"}}',
            ARRAY[{rec_seq}]::public.event_rec_seq[])
    """, project=6), role="bind_worker")
    gate.expect("not_due", 6)
    assert db.query("SELECT count(*) FROM dashboard_runs WHERE project_id = 6") == "0"
    gate.finish(gate.prepare(8, [(6, 1, 1)]))
    assert gate.expect("admitted", 6)["total_events"] == 200
    db.query(scoped(f"""
        SELECT public.deletion_append_request(6, '{key(43)}', '{{"kind":"record_ids"}}',
            ARRAY[{rec_seq + 1}]::public.event_rec_seq[])
    """, project=6), role="bind_worker")
    gate.expect("deletion_changed", 6)
    print("PASS concurrent tombstone fence, journal record exclusions and stale replay evidence")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-first-events-") as directory:
        scratch = Path(directory)
        package = scratch / "mesh"
        shutil.copytree(HERE / "mesh", package)
        manifest = package / "mesh.toml"
        manifest.write_text(manifest.read_text()
            .replace('"../.."', json.dumps(str(HERE.parent)))
            .replace('"../../../runs"', json.dumps(str(HERE.parent.parent / "runs"))))
        binary = scratch / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary],
                       check=True, timeout=120)
        with DATABASE["POSTGRES"](scratch) as db:
            DATABASE["bootstrap"](db, through=MIGRATION)
            migrations = ROOT / "db/migrations/postgres"
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1",
                            "-f", migrations / f"{MIGRATION}.down.sql",
                            "-f", migrations / f"{MIGRATION}.up.sql"], check=True, timeout=20)
            db.query(f"""
                INSERT INTO organizations (id, slug, name)
                SELECT ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
                       'fixture-' || n, 'Fixture ' || n FROM generate_series(3, 6) AS n;
                INSERT INTO projects (org_id, slug, name)
                SELECT id, slug, name FROM organizations WHERE slug LIKE 'fixture-%' ORDER BY id;
                INSERT INTO users (id) VALUES ('{OWNER}');
                INSERT INTO memberships (org_id, user_id, role)
                SELECT id, '{OWNER}'::uuid, 'owner' FROM organizations;
                INSERT INTO loader_raw_project_states (project_id, deleted) SELECT id, false FROM projects;
                INSERT INTO loader_raw_snapshots (version, projects)
                SELECT 1, jsonb_object_agg(id, jsonb_build_object('registry_empty', id = 3, 'logs_retention_days', 30))
                FROM projects;
                INSERT INTO loader_hosted_project_policy (project_id, default_field_policy, no_repo)
                SELECT id, true, true FROM projects WHERE id <> 3;
                SELECT setval('loader_segment_ordinal', 549755813888);
                INSERT INTO loader_shards (shard_id) SELECT generate_series(1, 8);
                INSERT INTO loader_write_targets
                    (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
                     reader_user, writer_user, qualification, frozen)
                SELECT id, endpoint, id, 'default', 'fixture', '/fixture/logs', '/fixture/events',
                    'reader', 'writer', 'disposable PostgreSQL fixture', false
                FROM (VALUES ('{LIVE_TARGET}'::uuid, 'http://127.0.0.1:8123'),
                             ('{RESTORED_TARGET}'::uuid, 'http://127.0.0.1:8124')) AS targets(id, endpoint);
                INSERT INTO loader_write_shards SELECT shard_id, '{LIVE_TARGET}'::uuid FROM loader_shards;
            """)
            db.query("SELECT status FROM dashboard_admit_first_events(1, NULL)", role="bind_api", error="42501")
            db.query("SELECT * FROM loader_unit_parts", role="bind_worker", error="42501")
            print("PostgreSQL", db.query("SHOW server_version"), flush=True)
            gate = Gate(db, binary)
            verify_thresholds(gate)
            verify_grace(gate)
            verify_deletion(gate)


if __name__ == "__main__":
    main()
