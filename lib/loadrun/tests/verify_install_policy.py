#!/usr/bin/env python3
"""Exercise the install-sample migration as the non-superuser database owner."""

from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "services/api/tests"))
from verify_install import FINISH, prepare_unit, provision  # noqa: E402


def verify(db):
    provision(db)
    migrations = ROOT / "db/migrations/postgres"
    up, = migrations.glob("*_load_install_sample.up.sql")
    down, = migrations.glob("*_load_install_sample.down.sql")
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", down, "-f", up], check=True, timeout=20)
    db.query("""
        INSERT INTO loader_raw_project_states VALUES (1, false), (2, false);
        INSERT INTO loader_raw_snapshots VALUES (7, '{"1":{"registry_empty":true},"2":{"registry_empty":false}}');
    """)
    segment = prepare_unit(db)
    positions = f"SELECT * FROM public.loader_install_positions(1, {segment}) ORDER BY project_id"
    db.query(positions, "bind_api", error="42501")
    assert db.query(positions, "bind_loader") == f"1|{segment}|0"
    assert db.query(f"""
        SELECT public.loader_observe_raw_install_record(2, {segment}, 1, 1795706400000000000,
            'fixture', 'dev', '', 9::smallint, 'null')
    """, "bind_loader") == "f"
    observation = (f"SELECT public.loader_observe_raw_install_record(1, {segment}, 0, 1795706400000000000, "
                   "'fixture', 'dev', '', 9::smallint, '1e130000')")
    db.query(observation, "bind_api", error="42501")
    assert db.query(observation, "bind_loader") == "t"
    assert db.query(positions, "bind_loader") == ""
    assert db.query(observation, "bind_loader") == "f"
    assert db.query("SELECT shape, body, release IS NULL FROM project_install_progress") == 'unmatched|"<omitted>"|t'
    db.query("UPDATE public.loader_raw_project_states SET deleted = true WHERE project_id = 1")
    assert db.query(observation, "bind_loader") == "f"
    assert db.query("SELECT count(*) FROM project_install_progress") == "0"
    db.query("DELETE FROM public.projects WHERE id = 1; UPDATE loader_raw_project_states SET deleted = false WHERE project_id = 1")
    assert db.query(observation, "bind_loader") == "f"
    assert db.query("SELECT count(*) FROM project_install_progress") == "0"


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-install-policy-") as directory, FINISH["PG_FIXTURE"](Path(directory)) as db:
        verify(db)
    print("PASS migration replay, non-owner grants, pinned registry, bounded JSON, first-winner and deletion")
