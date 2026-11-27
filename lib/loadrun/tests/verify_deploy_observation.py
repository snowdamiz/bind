#!/usr/bin/env python3
"""Verify first-release annotations through native load finish and PostgreSQL."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[3]
FINISH = runpy.run_path(str(ROOT / "db/tests/migrations/load_finish/verify.py"))
MIGRATION = "20261127072500_deploy_release_observation"
TARGET = FINISH["LIVE_TARGET"]
SHA = "a" * 40
RECEIVED = 1_735_689_600_123_456_789


def visible(db, project=None):
    scope = f"SET bind.project_id = '{project}';" if project is not None else ""
    return db.query(f"""
        {scope} SELECT id, service, release, (extract(epoch FROM occurred_at) * 1000000)::bigint,
            origin, commit_sha IS NULL AND commit_url IS NULL
        FROM public.deploys ORDER BY service, release, id
    """, "bind_api")


def unit(db, shard, project, records, planned, drops):
    flush = FINISH["register"](db, shard, "release") + FINISH["DAY_NS"]
    rows = [(0, index, 0, flush, json.dumps({"service": service, "release": release}), None)
            for index, (service, release, _) in enumerate(records) if index in planned]
    first, (ordinal,) = FINISH["prepare"](db, shard, [FINISH["segment"]("release", 1, flush, len(records))],
        [(0, 0, project, f"release-{shard}", len(records))], rows, drops)
    data = FINISH["evidence"]([[200, False] for _ in records], [FINISH["counters"](project, 1, quota=3)])
    data["release_observations"] = records
    return first, FINISH["finish_sql"](shard, 1, first, TARGET, {str(ordinal): data})


def mark(db, shard, first):
    assert FINISH["request_write"](db, shard, 1, "first") == "f"
    FINISH["mark"](db, shard, first, 1, TARGET, "first", "logs")


def check_observations(db):
    owner, replica = visible(db, 1), visible(db, 2)
    assert owner.split("|", 1)[1] == replica.split("|", 1)[1] == "test|r1|0|first_release_record|t"
    assert owner != replica and visible(db) == "" and visible(db, 99) == ""
    records = [
        ["mobile", SHA, RECEIVED + 2000], ["mobile", SHA, RECEIVED],
        ["mobile", "too-old", RECEIVED], ["mobile", " ", RECEIVED],
        ["mobile", "x" * 1025, RECEIVED], [" ", "no-service", RECEIVED],
        ["worker", SHA, RECEIVED],
    ]
    first, finish = unit(db, 1, 1, records, [0, 1, 3, 4, 5, 6], [0, 0, 1, 0, 0])
    db.query(finish, "bind_loader", error="55000")
    assert visible(db, 1) == owner
    mark(db, 1, first)
    db.query(finish.replace("loader_finish_unit(1, 1,", "loader_finish_unit(1, 0,"), "bind_loader", error="55000")
    db.query(f"BEGIN; {finish}; SELECT 1/0; COMMIT", "bind_loader", error="22012")
    assert visible(db, 1) == owner
    assert db.query(f"SELECT settled_at IS NULL FROM loader_units WHERE first_ordinal={first}") == "t"
    assert db.query(f"SET bind.project_id='2'; {finish}; SHOW bind.project_id", "bind_loader") == "6|0\n2"
    published = visible(db, 1)
    assert [row.split("|", 1)[1] for row in published.splitlines()] == [
        f"mobile|{SHA}|{RECEIVED // 1000}|first_release_record|t",
        "test|r1|0|first_release_record|t",
        f"worker|{SHA}|{RECEIVED // 1000}|first_release_record|t",
    ]
    assert db.query(finish, "bind_loader") == "6|0"

    # An older receive time arriving in a different unit preserves the first visible ID and time.
    first, finish = unit(db, 2, 1, [["mobile", SHA, RECEIVED - 1_000_000]], [0], [0] * 5)
    mark(db, 2, first)
    assert db.query(finish, "bind_loader") == "1|0"
    assert visible(db, 1) == published and visible(db, 2) == replica
    print("PASS native evidence, exact marks, stale lease, mixed records, atomic rollback, replay, and tenant reads")

    # Prepare while the project is live, then delete through the journal before settlement.
    first, finish = unit(db, 3, 1, [["mobile", "after-delete", RECEIVED]], [0], [0] * 5)
    mark(db, 3, first)
    delete = """
        SET bind.org_id = 'b936efc5-1470-4a60-be96-326db8fd3df4'; SET bind.project_id = '1';
        SELECT public.deletion_append_request(1, '07ca937d-8bd4-49d2-8632-92bc4a249f27', '{"kind":"project"}');
    """
    assert db.query(f"BEGIN; {delete} ROLLBACK", "bind_worker") == "1"
    assert visible(db, 1) == published
    assert db.race(delete.strip().removesuffix(";"), finish, first_role="bind_worker") == (["1"], "1|0")
    assert visible(db, 1) == "" and visible(db, 2) == replica
    print("PASS journal rollback retains annotations and project deletion purges and fences publication")


def check_constraints(db):
    psql = """
        INSERT INTO public.deploys (project_id, occurred_at, service, release, origin, commit_sha, commit_url)
        VALUES (2, now(), 'test', 'r1', 'push', '{sha}', '{url}')
    """
    url = f"https://github.com/org/repo/commit/{SHA}"
    db.query(psql.format(sha=SHA, url=url), "bind_api", error="42501")
    db.query(psql.format(sha=SHA, url=url), "bind_loader", error="42501")
    stmt = "SET bind.project_id='2'; " + psql
    for bad_sha, bad_url in ((SHA, url.replace("https:", "javascript:")),
                             ("bad", url), ("b" * 40, url), (SHA, url.replace("/repo/", "/../"))):
        db.query(stmt.format(sha=bad_sha, url=bad_url), "bind_migrator", error="23514")
    db.query(stmt.format(sha=SHA, url=url).replace("'push'", "'unknown'"), "bind_migrator", error="23514")
    db.query(stmt.format(sha=SHA, url=url).replace("'push'", "'first_release_record'"), "bind_migrator", error="23514")
    for origin in ("push", "deployment_status"):
        db.query(stmt.format(sha=SHA, url=url).replace("'push'", f"'{origin}'"), "bind_migrator")
    assert len(visible(db, 2).splitlines()) == 3
    db.query("DELETE FROM projects WHERE id = 2")
    assert visible(db, 2) == ""
    print("PASS read-only grants, closed origin and commit metadata, partial uniqueness, and project cascade")


def main():
    with tempfile.TemporaryDirectory(prefix="bind-deploy-observation-") as work, FINISH["PG_FIXTURE"](work) as db:
        print(db.run("postgres", "--version").strip(), flush=True)
        db.query("""
            CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_api LOGIN; CREATE ROLE bind_worker LOGIN;
            CREATE ROLE bind_loader LOGIN; CREATE ROLE bind_gateway LOGIN; CREATE ROLE bind_load_dispatcher LOGIN;
        """, database="postgres")
        db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ["PATH"]])
        pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{MIGRATION}.up.sql"]
        for _ in range(2):
            migrate["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
        db.query(f"""
            INSERT INTO organizations (id, slug, name) VALUES
                ('b936efc5-1470-4a60-be96-326db8fd3df4', 'first', 'First'),
                ('e5894d73-808b-44d7-aa13-160887e2c489', 'second', 'Second');
            INSERT INTO projects (org_id, slug, name) SELECT id, slug, name FROM organizations ORDER BY slug;
            INSERT INTO loader_raw_project_states VALUES (1, false), (2, false);
            SELECT setval('loader_segment_ordinal', 549755813888);
            INSERT INTO loader_shards VALUES (1), (2), (3), (20);
            INSERT INTO loader_write_targets
                (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
                 reader_user, writer_user, qualification, frozen)
            VALUES ('{TARGET}', 'http://127.0.0.1:8123', '{TARGET}', 'default', 'fixture',
                '/fixture/logs', '/fixture/events', 'reader', 'writer', 'disposable PostgreSQL fixture', false);
            INSERT INTO loader_write_shards SELECT shard_id, '{TARGET}'::uuid FROM loader_shards;
        """)
        assert db.query("SELECT relrowsecurity AND relforcerowsecurity FROM pg_class WHERE relname = 'deploys'") == "t"
        assert db.query("SELECT count(*) FROM deploys", "bind_migrator") == "0"
        db.query("SELECT loader_record_first_finish(0, 0, '[]', '{}', 0)", "bind_loader", error="42501")
        FINISH["test_mesh"](db)
        check_observations(db)
        check_constraints(db)
        for direction in ("down", "up"):
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                            FINISH["MIGRATIONS"] / f"{MIGRATION}.{direction}.sql"], check=True, timeout=15)
        assert db.query("SELECT count(*) FROM deploys") == "0"
        assert db.query("SELECT count(*) FROM loader_units WHERE settled_at IS NOT NULL") == "4"
        print("PASS migration reversal and reapply preserve settled units")


if __name__ == "__main__":
    main()
