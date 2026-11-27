#!/usr/bin/env python3
"""Exercise the PostgreSQL deletion journal and Mesh reader in isolation."""

import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
POSTGRES = runpy.run_path(str(HERE.parent / "loader_metadata/verify.py"))["Postgres"]
BOOTSTRAP = runpy.run_path(str(HERE.parent / "event_visibility/verify.py"))["bootstrap"]
MIGRATION = "20261127020900_deletion_journal"
MIGRATIONS = ROOT / "db/migrations/postgres"
OLD = "20261127002251_llm_metering"
API = "bind_api"
LOADER = "bind_loader"
WORKER = "bind_worker"
OWNER = "bind_migrator"
MAX_SEQ = 18446744073709551615


def org_id(org):
    return f"00000000-0000-0000-0000-{org:012d}"


def scoped(project, sql, *, org=None):
    org = project if org is None else org
    return f"SET LOCAL bind.project_id = '{project}'; SET LOCAL bind.org_id = '{org_id(org)}'; {sql}"


def append(project, request, kind, records=(), **selector):
    request_id = f"20000000-0000-0000-0000-{request:012d}"
    payload = json.dumps(dict(kind=kind, **selector))
    values = ",".join(map(str, records))
    return (
        f"SELECT public.deletion_append_request({project}, '{request_id}', "
        f"$selector${payload}$selector$, ARRAY[{values}]::public.event_rec_seq[])"
    )


def snapshot(db, project=1, *, org=None, role=API, target=None):
    target = project if target is None else target
    sql = f"SELECT epoch, decision, rec_seqs FROM public.deletion_read_snapshot({target})"
    raw = db.query(scoped(project, sql, org=org), role)
    if not raw:
        return None
    epoch, decision, records = raw.split("|")
    return int(epoch), decision, json.loads(records)


def mesh_read(db, binary, project=1, *, org=None, role=API, expected=None, error=None):
    org = project if org is None else org
    env = dict(os.environ, JOURNAL_TEST_PG=db.url(role, "bind_test"),
               JOURNAL_TEST_PROJECT=str(project), JOURNAL_TEST_ORG=org_id(org))
    result = subprocess.run([binary], env=env, text=True, capture_output=True, timeout=10)
    if error:
        assert result.returncode == 1 and error in result.stderr, result
    else:
        assert result.returncode == 0 and result.stdout.strip() == expected, result


def apply_migration(db):
    # All old migrations have already been applied by the common fixture.
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = runner["postgres_pairs"]()
    for _ in range(2):
        runner["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)


def verify(db, binary):
    assert snapshot(db) == (0, "exclude_records", [])
    assert snapshot(db, 3, org=1) == (1, "project_deleted", [])
    assert snapshot(db, target=2) is None
    assert snapshot(db, org=2) is None
    assert db.query("SELECT * FROM public.deletion_read_snapshot(1)", API) == ""
    assert snapshot(db, role=LOADER) == (0, "exclude_records", [])
    mesh_read(db, binary, expected="0|1|")
    mesh_read(db, binary, org=2, error="unavailable for the authorized project")
    mesh_read(db, binary, project=3, org=1, expected="1|3|project_deleted")
    for table in ("deletion_project_epochs", "deletion_requests", "deletion_request_records"):
        db.query(f"SELECT * FROM public.{table}", API, error="42501")
        db.query(f"SELECT * FROM public.{table}", WORKER, error="42501")
    db.query(scoped(1, append(1, 1, "record_ids", [14])), API, error="42501")
    db.query(scoped(1, append(2, 1, "record_ids", [14])), WORKER, error="42501")
    db.query(scoped(1, append(1, 1, "record_ids", [14]), org=2), WORKER, error="42501")
    print("PASS journal is scoped to both authorized IDs and preserves legacy tombstones")

    first = scoped(1, append(1, 1, "record_ids", [MAX_SEQ, 12, 12]))
    retry = scoped(1, append(1, 1, "record_ids", [12, MAX_SEQ]))
    left, right = db.race(first, retry, WORKER, WORKER)
    assert (left, right) == (["1"], "1")
    assert snapshot(db) == (1, "exclude_records", ["12", str(MAX_SEQ)])
    mesh_read(db, binary, expected=f"1|1|12,{MAX_SEQ}")
    db.query(scoped(1, append(1, 1, "record_ids", [13])), WORKER, error="22023")
    db.query(scoped(1, append(1, 1, "project")), WORKER, error="22023")
    db.query(scoped(1, append(1, 2, "actor", value_digest="unkeyed text")), WORKER, error="22023")
    assert snapshot(db, 2) == (0, "exclude_records", [])
    print("PASS concurrent retry preserves one epoch and exact UInt64 identities")

    with subprocess.Popen(db.psql(API, "bind_test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as reader:
        select = scoped(1, "SELECT epoch, rec_seqs FROM public.deletion_read_snapshot(1)")
        reader.stdin.write(f"BEGIN ISOLATION LEVEL REPEATABLE READ; {select};\n")
        reader.stdin.flush()
        old = reader.stdout.readline().strip()
        assert old.startswith("1|"), old
        assert db.query(scoped(1, append(1, 2, "record_ids", [11, 12])), WORKER) == "2"
        reader.stdin.write("SELECT epoch, rec_seqs FROM public.deletion_read_snapshot(1);\n")
        reader.stdin.flush()
        assert reader.stdout.readline().strip() == old
        reader.stdin.write("COMMIT;\n\\q\n")
        reader.stdin.flush()
        assert reader.wait(timeout=5) == 0
    assert snapshot(db) == (2, "exclude_records", ["11", "12", str(MAX_SEQ)])

    db.query(f"BEGIN; {scoped(1, append(1, 3, 'project'))}; ROLLBACK;", WORKER)
    assert snapshot(db)[0] == 2
    assert db.query("SELECT count(*) FROM loader_raw_project_states WHERE project_id = 1") == "0"
    assert db.query(scoped(1, append(1, 3, "actor", value_digest="a" * 64)), WORKER) == "3"
    assert snapshot(db) == (3, "pending", [])
    mesh_read(db, binary, error="deletion resolution is pending")
    assert db.query(scoped(1, append(1, 4, "field", field_id="fld_User", value_digest="b" * 64)),
                    WORKER) == "4"
    assert snapshot(db) == (4, "pending", [])
    assert db.query(scoped(1, append(1, 5, "project")), WORKER) == "5"
    assert snapshot(db) == (5, "project_deleted", [])
    assert db.query("SELECT deleted FROM loader_raw_project_states WHERE project_id = 1") == "t"
    mesh_read(db, binary, expected="5|1|project_deleted")
    print("PASS one-snapshot reads, rollback, pending selectors, and atomic loader tombstone")

    assert db.query(scoped(2, append(2, 10, "record_ids", list(range(1025)))), WORKER) == "1"
    assert len(snapshot(db, 2)[2]) == 1025
    mesh_read(db, binary, project=2, error="exceeds 1024 record identities")
    db.query((MIGRATIONS / f"{MIGRATION}.down.sql").read_text(), OWNER, error="55000")
    assert snapshot(db) == (5, "project_deleted", [])
    db.query("DELETE FROM public.projects WHERE id = 1")
    assert snapshot(db) is None
    db.query(f"""INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
        VALUES (1, '{org_id(2)}', 'another', 'Wrong org')""", error="42501")
    db.query(f"""INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
        VALUES (1, '{org_id(1)}', 'restored', 'Restored')""")
    assert snapshot(db) == (5, "project_deleted", [])
    print("PASS over-budget reads and live rollback fail closed, with tombstones retained across project restore")


def main():
    meshc = os.environ.get("MESHC") or ROOT / ".build/toolchain/bin/meshc"
    with TemporaryDirectory(prefix="bind-deletion-journal-") as work, POSTGRES(work) as db:
        BOOTSTRAP(db, through=OLD)
        db.query(f"""INSERT INTO public.projects (org_id, slug, name)
            VALUES ('{org_id(1)}', 'legacy', 'Legacy tombstone');
            INSERT INTO public.loader_raw_project_states VALUES (3, true)""")
        apply_migration(db)
        binary = Path(work) / "journal"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=90)
        print(db.query("SHOW server_version", database="postgres"), flush=True)
        verify(db, binary)


if __name__ == "__main__":
    main()
