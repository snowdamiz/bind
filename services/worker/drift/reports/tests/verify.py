#!/usr/bin/env python3
"""Exercise the Mesh report store against a disposable PostgreSQL cluster."""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
MIGRATION = "20261127102531_drift_report_store"


def org(project):
    return f"00000000-0000-0000-0000-{project:012d}"


@dataclass(frozen=True)
class Pull:
    project: int = 1
    organization: str = org(1)
    repo: int = 901
    number: int = 9
    head: str = "a" * 40
    base: str = "1" * 40

    def args(self):
        return str(self.project), self.organization, str(self.repo), str(self.number), self.head, self.base


@dataclass(frozen=True)
class Admission:
    pull: Pull
    token: str
    epoch: str

    def args(self):
        return *self.pull.args(), self.token, self.epoch


class Fixture:
    def __init__(self, db, binary):
        self.db = db
        self.binary = binary

    def call(self, command, args, *, error=None, discard=False):
        result = subprocess.run(
            [self.binary, command, *args],
            env={**os.environ, "BIND_DRIFT_REPORT_GATE_PG": self.db.url("bind_worker", "bind_test")},
            text=True, stdout=subprocess.DEVNULL if discard else subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=10,
        )
        if error:
            assert result.returncode == 1 and error in result.stdout, result
            assert "fixture-secret-marker" not in result.stdout + result.stderr, result
            return None
        assert result.returncode == 0, result
        return None if discard else result.stdout.strip()

    def begin(self, pull):
        result = self.call("begin", pull.args())
        if result == "unavailable":
            return None
        return Admission(pull, *result.split())

    def publish(self, admission, report="empty", *, current=None, **kwargs):
        if current is None:
            current = admission.pull
        return self.call("publish", (*admission.args(), str(current.repo), str(current.number),
                                     current.head, current.base, report), **kwargs)

    def receipt(self, admission):
        return self.call("receipt", admission.args())

    def current(self, pull):
        return self.db.query(f"""
            SELECT published_report_id FROM public.drift_report_pulls
            WHERE (project_id, repo_id, pull_number) = ({pull.project}, {pull.repo}, {pull.number})
        """)

    def race(self, writer, publish, *, role="bind_test_admin"):
        # Hold a real uncommitted writer until PostgreSQL reports the Mesh session waiting.
        with subprocess.Popen(self.db.psql(role, "bind_test"), stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as owner:
            try:
                owner.stdin.write(f"BEGIN;\n{writer};\n\\echo LOCKED\n")
                owner.stdin.flush()
                for line in owner.stdout:
                    if line.strip() == "LOCKED":
                        break
                else:
                    raise AssertionError(owner.stderr.read())

                with ThreadPoolExecutor(max_workers=1) as workers:
                    waiter = workers.submit(publish)
                    try:
                        deadline = time.monotonic() + 2
                        while time.monotonic() < deadline:
                            if self.db.query("""
                                SELECT EXISTS (SELECT FROM pg_stat_activity
                                  WHERE usename = 'bind_worker' AND query LIKE '%drift_report_publish(%'
                                    AND cardinality(pg_blocking_pids(pid)) > 0)
                            """) == "t":
                                break
                            assert not waiter.done(), waiter.result()
                            time.sleep(0.01)
                        else:
                            raise AssertionError("Mesh publisher did not wait for the writer")
                    finally:
                        owner.stdin.write("COMMIT;\n\\q\n")
                        owner.stdin.flush()
                        assert owner.wait(timeout=5) == 0, owner.stderr.read()
                    return waiter.result(timeout=5)
            finally:
                if owner.poll() is None:
                    owner.kill()


def verify(db, fixture):
    first = Pull()
    second_tenant = replace(first, project=2, organization=org(2))
    assert fixture.begin(replace(first, organization=org(2))) is None
    assert fixture.begin(replace(first, repo=902)) is None
    assert fixture.begin(replace(first, project=2)) is None
    original = fixture.begin(first)
    tenant_two = fixture.begin(second_tenant)
    assert original.epoch == tenant_two.epoch == "0" and original.token != tenant_two.token
    assert fixture.begin(first) == original
    assert fixture.receipt(original) == "missing"
    fixture.publish(original, discard=True)
    original_id = fixture.receipt(original).split()[1]
    assert fixture.publish(original) == f"already_published {original_id}"
    assert fixture.current(first) == original_id
    assert fixture.publish(tenant_two, "unknown").startswith("published ")
    assert fixture.current(second_tenant) != original_id
    assert fixture.publish(replace(original, pull=second_tenant)) == "superseded"
    assert fixture.receipt(replace(original, pull=replace(first, organization=org(2)))) == "missing"
    db.query("SELECT * FROM public.drift_reports", "bind_worker", error="42501")
    db.query("""
        SELECT public.drift_report_receipt(1, 901, 9, repeat('a', 40), repeat('1', 40), 0)
    """, "bind_api", error="42501")
    print("PASS tenant scopes, link authority, empty/nonempty publication, exact replay and discarded acknowledgement")

    stale = fixture.begin(replace(first, head="b" * 40))
    newest = fixture.begin(replace(first, head="c" * 40))
    assert fixture.current(first) == original_id
    assert fixture.publish(stale) == "superseded"
    assert fixture.receipt(stale) == "missing"
    fixture.publish(newest, "invalid", error="invalid drift report findings")
    assert fixture.receipt(newest) == "missing"
    assert fixture.current(first) == original_id

    with ThreadPoolExecutor(max_workers=2) as workers:
        left = workers.submit(fixture.publish, newest, "known")
        right = workers.submit(fixture.publish, newest, "known")
        results = [left.result(), right.result()]
    newest_id = fixture.current(first)
    assert sorted(results) == [f"already_published {newest_id}", f"published {newest_id}"]
    assert fixture.publish(newest, "unknown") == f"already_published {newest_id}"
    assert fixture.publish(original) == fixture.publish(stale) == "superseded"
    assert fixture.receipt(original) == f"receipt {original_id}"
    rows = json.loads(db.query("""
        SELECT jsonb_agg(jsonb_build_object('id', id, 'project', project_id, 'merge_base', merge_base_sha,
            'findings', findings) ORDER BY project_id, id) FROM public.drift_reports
    """))
    empty, known, unknown = rows
    assert empty == {"id": int(original_id), "project": 1, "merge_base": None, "findings": []}
    assert known["id"] == int(newest_id) and known["merge_base"] == "d" * 40
    removed, severity = known["findings"]
    assert removed == {
        "kind": "field_removed", "level": "breaking", "base_site_id": "18446744073709551615",
        "head_site_id": "18446744073709551614", "base_hole": 1, "head_hole": None,
        "template_id": "1", "event_type_id": "evt_Paid", "field_id": "fld_Price", "pii_class": None,
        "item_ids": ["itm_Price"], "alert_rule_ids": ["alr_Price"],
    }
    assert severity["kind"] == "severity_changed" and severity["level"] == "warning"
    assert severity["item_ids"] == severity["alert_rule_ids"] == []
    assert unknown["project"] == 2 and unknown["findings"][0]["level"] == "warning"
    for key in ("template_id", "event_type_id", "field_id", "item_ids", "alert_rule_ids"):
        assert unknown["findings"][0][key] is None
    assert "fixture" not in json.dumps(rows)
    print("PASS overlapping admissions, concurrent publication, immutable history and closed finding facts")

    moved = replace(newest.pull, base="2" * 40)
    assert fixture.publish(newest, current=moved) == "pull_changed"
    assert fixture.publish(newest, current=replace(newest.pull, number=12)) == "pull_changed"
    moved_admission = fixture.begin(moved)
    assert moved_admission.token != newest.token
    assert fixture.publish(newest, "known") == "superseded"
    assert fixture.publish(moved_admission, current=newest.pull) == "pull_changed"
    moved_id = fixture.publish(moved_admission, "refs-unknown").split()[1]
    unresolved = json.loads(db.query(f"SELECT findings FROM public.drift_reports WHERE id = {int(moved_id)}"))
    assert unresolved[0]["field_id"] == "fld_Price"
    assert unresolved[0]["item_ids"] is None and unresolved[0]["alert_rule_ids"] is None
    assert fixture.current(moved) == moved_id
    assert fixture.publish(moved_admission, "refs-unknown") == f"already_published {moved_id}"
    assert fixture.receipt(newest) == f"receipt {newest_id}"
    returned = fixture.begin(newest.pull)
    assert returned.token != newest.token
    assert fixture.publish(newest) == "superseded"
    assert fixture.publish(returned, "known") == f"already_published {newest_id}"
    assert fixture.current(moved) == newest_id
    assert db.query("SELECT count(*) FROM public.drift_reports WHERE project_id = 1") == "3"
    print("PASS stale base and wrong pull, moved-base convergence and prior-basis return")

    record_delete = f"""
        SET LOCAL bind.org_id = '{org(1)}'; SET LOCAL bind.project_id = '1';
        SELECT public.deletion_append_request(1, gen_random_uuid(), '{{"kind":"record_ids"}}', ARRAY[123]::public.event_rec_seq[])
    """
    assert fixture.race(record_delete, lambda: fixture.publish(returned), role="bind_worker") == "authority_changed"
    assert fixture.receipt(returned) == "missing"
    assert fixture.current(first) == newest_id
    new_epoch = fixture.begin(returned.pull)
    assert new_epoch.epoch == "1" and new_epoch.token != returned.token
    assert fixture.publish(new_epoch, "known").startswith("published ")
    assert fixture.publish(returned) == "authority_changed"

    unlink = "DELETE FROM public.project_repositories WHERE (project_id, repo_id) = (1, 901)"
    relink = "INSERT INTO public.project_repositories (project_id, repo_id) VALUES (1, 901)"
    assert fixture.race(unlink, lambda: fixture.publish(new_epoch)) == "authority_changed"
    assert fixture.begin(first) is None and fixture.receipt(new_epoch) == "missing"
    assert db.query("SELECT count(*) FROM public.drift_reports WHERE project_id = 1") == "0"
    db.query(relink)
    after_unlink = fixture.begin(new_epoch.pull)
    assert after_unlink.token != new_epoch.token
    assert fixture.publish(new_epoch) == "superseded"
    assert fixture.publish(after_unlink).startswith("published ")
    assert fixture.race(f"{unlink}; {relink}", lambda: fixture.publish(after_unlink)) == "authority_changed"
    assert fixture.publish(after_unlink) == "superseded"
    assert fixture.receipt(after_unlink) == "missing"
    assert fixture.receipt(tenant_two).startswith("receipt ")

    project_delete = f"""
        SET LOCAL bind.org_id = '{org(2)}'; SET LOCAL bind.project_id = '2';
        SELECT public.deletion_append_request(2, gen_random_uuid(), '{{"kind":"project"}}')
    """
    assert fixture.race(project_delete, lambda: fixture.publish(tenant_two), role="bind_worker") == "authority_changed"
    assert fixture.begin(tenant_two.pull) is None and fixture.receipt(tenant_two) == "missing"
    assert db.query("SELECT count(*) FROM public.drift_reports WHERE project_id = 2") == "1"
    db.query("DELETE FROM public.projects WHERE id = 2")
    assert db.query("SELECT count(*) FROM public.drift_reports") == "0"
    print("PASS blocked commits recheck epoch, project deletion, unlink and unlink/relink authority")


def main():
    with TemporaryDirectory(prefix="bind-drift-report-store-") as directory:
        scratch = Path(directory)
        package = scratch / "mesh"
        package.mkdir()
        shutil.copyfile(HERE / "main.mpl", package / "main.mpl")
        reports = json.dumps(str(HERE.parent))
        analysis = json.dumps(str(HERE.parent.parent / "analysis"))
        references = json.dumps(str(HERE.parent.parent / "references"))
        (package / "mesh.toml").write_text(
            '[package]\nname = "bind-drift-report-store-fixture"\nversion = "0.1.0"\n'
            f'[dependencies]\nbind-drift-reports = {{ path = {reports} }}\n'
            f'bind-drift-analysis = {{ path = {analysis} }}\n'
            f'bind-drift-references = {{ path = {references} }}\n'
        )
        binary = scratch / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=120)
        with DATABASE["POSTGRES"](scratch) as db:
            DATABASE["bootstrap"](db, through=MIGRATION)
            db.query("""
                INSERT INTO public.project_repositories (project_id, repo_id) VALUES (1, 901), (2, 901), (2, 902);
            """)
            print("PostgreSQL", db.query("SHOW server_version"))
            verify(db, Fixture(db, binary))
            down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            db.query(down.read_text(), "bind_migrator")
            assert db.query("SELECT to_regclass('public.drift_reports') IS NULL") == "t"
            print("PASS report-store down migration")


if __name__ == "__main__":
    main()
