#!/usr/bin/env python3
"""Exercise project matcher actors with real registry publications on disposable databases."""

import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
PUBLISH = runpy.run_path(str(ROOT / "lib/registry/tests/verify.py"))
EVENT = PUBLISH["EVENT"]


def setup(db):
    roles = ("bind_migrator", "bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
             "bind_worker", "bind_worker_sandbox")
    for role in roles:
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    migration = runpy.run_path(str(ROOT / "scripts/migrate"))
    migration["migrate_postgres"](db.url("bind_migrator", "bind_test"), migration["postgres_pairs"]())
    db.query(f"""
        ALTER SEQUENCE registry_templates_storage_id_seq RESTART WITH 9007199254740993;
        ALTER SEQUENCE registry_event_types_storage_id_seq RESTART WITH 9223372036854775806;
        INSERT INTO organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations ORDER BY slug;
        INSERT INTO registry_event_types (project_id, id, name)
            VALUES (1, '{EVENT}', 'fixture.publish'), (2, '{EVENT}', 'fixture.publish');

        CREATE FUNCTION fixture_bad_storage() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            NEW.bundle := jsonb_set(NEW.bundle, '{{storage,version}}', '2');
            RETURN NEW;
        END;
        $$;
        CREATE TRIGGER zz_fixture_bad_storage BEFORE INSERT ON registry_project_snapshots
        FOR EACH ROW WHEN (NEW.project_id = 1 AND NEW.snapshot_version = 7)
        EXECUTE FUNCTION fixture_bad_storage();
    """)


def pin_unit(db):
    floor = int(db.query("SELECT loader_register_stream(1, 'matcher', 'boot')", "bind_gateway"))
    assert db.query("SELECT loader_acquire_lease(1, 'matcher', 120000)", "bind_loader") == "1"
    db.query(f"""
        SELECT loader_pin_unit(1, 1, (SELECT version FROM registry_snapshot_clock), '{{"1":30,"2":30}}',
            jsonb_build_array(jsonb_build_object('gateway_id', 'matcher', 'boot_id', 'boot',
                'segment_no', 1, 'wire_sha256', repeat('a', 64), 'original_rows', 2,
                'flush_ns', {floor}, 'closed', false)));
    """, "bind_loader")
    assert db.query("SELECT snapshot_version FROM loader_units WHERE shard_id = 1", "bind_loader") == "4"


def inspect(db, project, version, expected, *, pii="none"):
    raw = db.query(f"SELECT bundle FROM registry_project_snapshots "
                   f"WHERE project_id = {project} AND snapshot_version = {version}")
    body = json.loads(raw)
    assert set(body) == {"specs", "storage"}, body
    assert body["specs"] == [PUBLISH["encode"](spec) for spec in expected], body
    assert body["storage"]["version"] == 1, body
    catalogs = db.query(f"SELECT id, storage_id FROM registry_templates WHERE project_id = {project}")
    template_ids = dict(row.split("|") for row in catalogs.splitlines())
    event_id = db.query(f"SELECT storage_id FROM registry_event_types WHERE project_id = {project}")
    assert int(event_id) == 9223372036854775805 + project
    metadata = [
        PUBLISH["storage_parser"](spec, template_ids[spec["template"]], event_id, {"fld_order": "i01"})
        for spec in expected
    ]
    for entry in metadata:
        assert int(entry["template_storage_id"]) > 2**53
        for field in entry["fields"]:
            field["pii"] = pii
    assert body["storage"]["parsers"] == metadata, body


def run_actor_test(db, fixture, work):
    spec = PUBLISH["spec"]
    sdk = spec("tpl_Args", {"kind": "args", "strings": ["order ", " paid"]},
               [PUBLISH["field"]("order", "int", {"arg": 0})],
               [{"args": [17], "expect": {"order": 17}}])
    obj = spec("tpl_Object", {"kind": "object", "shape": ["order.id", "order"]}, [],
               [{"object": {"order": {"id": 17}}, "expect": {}}])
    prefix = spec("tpl_Prefix", {"kind": "text", "segments": [
        {"lit": "payment "}, {"hole": "count", "class": "int"}, {"lit": " done"},
    ]}, [], [{"line": "payment 17 done", "expect": {}}])
    recovery = spec("tpl_Recover", {"kind": "text", "segments": [{"lit": "recovery complete"}]}, [],
                    [{"line": "recovery complete", "expect": {}}])
    for draft in [sdk, obj, prefix, recovery]:
        fixture.register(draft, slots={"fld_order": "i01"})
    fixture.register(prefix, project=2)
    assert fixture.publish(sdk) == 2
    assert fixture.publish(obj) == 3
    assert fixture.publish(prefix, project=2) == 4
    inspect(db, 1, 3, [sdk, obj])
    inspect(db, 2, 4, [prefix])
    pin_unit(db)
    db.query("""
        REVOKE SELECT ON registry_templates, registry_event_types, registry_fields,
            registry_parser_specs, registry_live_versions FROM bind_loader
    """)

    print("PASS publisher persisted byte-exact specs and decimal IDs wider than 53 bits", flush=True)

    signals = work / "signals"
    signals.mkdir()
    env = {**os.environ, "BIND_MATCHER_SIGNALS": str(signals),
           "BIND_MATCHER_LOADER_URL": db.url("bind_loader", "bind_test")}
    compiler = os.environ.get("MESHC_BIN", "meshc")
    log = work / "actors.log"
    with log.open("w") as output, subprocess.Popen([compiler, "test", HERE / "live"], env=env,
                                                    stdout=output, stderr=subprocess.STDOUT,
                                                    start_new_session=True) as actors:
        def wait_signal(name, deadline):
            while not (signals / name).exists():
                assert actors.poll() is None, log.read_text()
                if time.monotonic() >= deadline:
                    errors = {path.name: path.read_text() for path in signals.glob("error_*")}
                    reached = sorted(path.name for path in signals.iterdir())
                    raise AssertionError(f"missing {name}; reached {reached}; errors {errors}\n{log.read_text()}")
                time.sleep(0.01)

        try:
            wait_signal("old", time.monotonic() + 30)
            db.query("UPDATE registry_fields SET pii_class = 'secret' WHERE project_id = 1 AND id = 'fld_order'")
            started = time.monotonic()
            assert fixture.publish(prefix) == 5
            wait_signal("new", started + 12)
            elapsed = time.monotonic() - started
            assert elapsed <= 10
            inspect(db, 1, 5, [sdk, obj, prefix], pii="secret")
            print(f"PASS all four readers saw new matching in {elapsed:.3f}s from publish start", flush=True)

            db.query("""
                REVOKE SELECT ON registry_project_snapshots FROM bind_loader;
                GRANT SELECT (project_id, snapshot_version) ON registry_project_snapshots TO bind_loader;
            """)
            try:
                assert fixture.publish({**prefix, "version": 2}, project=2) == 6
                db.query("SET bind.project_id = '2'; SELECT * FROM loader_registry_snapshot(2, 6, 4)",
                         "bind_loader", error="42501")
                wait_signal("unchanged", time.monotonic() + 10)
            finally:
                db.query("GRANT SELECT ON registry_project_snapshots TO bind_loader")
            print("PASS unrelated publication moved the global pin with payload access revoked", flush=True)

            assert fixture.publish(recovery) == 7
            wait_signal("failed", time.monotonic() + 10)
            print("PASS malformed storage kept the previous ready bundle", flush=True)
            release = "f3a2c1b"
            recovery_v2 = {**recovery, "version": 2, "source": {**recovery["source"], "valid_from_commit": release}}
            assert fixture.publish(recovery_v2, release=release) == 8
            inspect(db, 1, 8, [sdk, obj, prefix, recovery, recovery_v2], pii="secret")
            inspect(db, 1, 3, [sdk, obj])
            assert actors.wait(timeout=20) == 0, log.read_text()
        finally:
            if actors.poll() is None:
                os.killpg(actors.pid, signal.SIGTERM)
                actors.wait(timeout=5)
            print(log.read_text(), end="", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-project-matcher-") as directory, PUBLISH["POSTGRES"](directory) as postgres:
        work = Path(directory)
        work.chmod(0o755)
        print(postgres.run("postgres", "--version").strip(), flush=True)
        setup(postgres)
        with PUBLISH["clickhouse"](work) as url:
            run_actor_test(postgres, PUBLISH["Fixture"](postgres, work, url), work)
