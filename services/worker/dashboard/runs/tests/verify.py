#!/usr/bin/env python3
"""Verify the native run store against an isolated PostgreSQL cluster."""

from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor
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
MIGRATION = "20261127075151_dashboard_runs"
OWNER = "10000000-0000-0000-0000-000000000001"
MEMBER = "10000000-0000-0000-0000-000000000002"
MINUTE = 60_000_000_000
DAY = 1440 * MINUTE


def key(number):
    return f"f0000000-0000-0000-0000-{number:012d}"


def org(project):
    return f"00000000-0000-0000-0000-{project:012d}"


class Gate:
    def __init__(self, db, binary, scratch):
        self.db, self.binary, self.scratch = db, binary, scratch
        self.now = int(db.query("SELECT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint"))

    def env(self, command, project, number, **extra):
        role = "bind_api" if command == "policy" else "bind_worker"
        options = dict(DB=self.db.url(role, "bind_test"), COMMAND=command, PROJECT=str(project),
                       ORG=org(project), RUN=key(number), ACTOR=OWNER)
        return os.environ | options | {name: str(value) for name, value in extra.items()}

    def call(self, command, project, number, **extra):
        result = subprocess.run([self.binary], env=self.env(command, project, number, **extra),
                                capture_output=True, text=True, timeout=12)
        assert result.returncode == 0, (command, project, number, result.stdout, result.stderr)
        return json.loads(result.stdout)

    def expect(self, status, command, project, number, **extra):
        result = self.call(command, project, number, **extra)
        assert result.get("status") == status, (status, command, project, number, result)
        return result

    @contextmanager
    def held(self, project, number, hold):
        ready = self.scratch / f"{project}-{number}-{hold}.ready"
        release = ready.with_suffix(".release")
        env = self.env("pipeline", project, number, HOLD=hold, READY=ready, RELEASE=release)
        with subprocess.Popen([self.binary], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as process:
            try:
                self.wait(ready.exists, process)
                def resume():
                    release.touch()
                    out, err = process.communicate(timeout=8)
                    assert process.returncode == 0, (out, err)
                    return json.loads(out)
                yield resume
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)

    @staticmethod
    def wait(probe, process=None):
        deadline = time.monotonic() + 4
        while not probe():
            assert process is None or process.poll() is None, process.communicate()
            assert time.monotonic() < deadline, "fixture did not reach the barrier"
            time.sleep(0.01)

    def first(self, **extra):
        return dict(SIGNAL="first", FIRST_NS=self.now - 4 * MINUTE, COUNT=200, TYPES=3) | extra

    def schema(self, first=40, last=40, count=100, **extra):
        return dict(SIGNAL="schema", FIRST_NS=self.now - first * MINUTE,
                    LAST_NS=self.now - last * MINUTE, COUNT=count) | extra

    def expire_lease(self, project):
        self.db.query(f"UPDATE dashboard_runs SET lease_until = clock_timestamp() - interval '1 second' "
                      f"WHERE project_id = {project} AND status = 'active'")

    def policy(self, project, mode, allowed=True, **extra):
        assert self.call("policy", project, 1, POLICY=mode, **extra) == {"allowed": allowed}

    def close(self, project, number):
        lease = self.expect("claimed", "claim", project, number)["lease"]
        self.expect("abandoned", "abandon", project, number, LEASE=lease)

    def editor_publish(self, project, head="NULL", error=None):
        return self.db.query(f"""
            SET LOCAL bind.project_id = '{project}';
            SELECT public.dashboard_publish_revision({project}, {head},
               '{{"spec_version":1,"pages":[],"items":[{{"id":"itm_existing"}}]}}',
               'user', '{OWNER}', 'edit', 'Fixture editor save', '[]')
        """, role="bind_api", error=error)

    def revisions(self, project):
        return self.db.query(f"SELECT count(*) FROM dashboard_revisions WHERE project_id = {project}")


def verify_replay(gate):
    e = gate.expect
    e("not_due", "admit", 1, 1, **gate.first(COUNT=199))
    e("admitted", "admit", 1, 1, **gate.first())
    e("replay", "admit", 1, 1, **gate.first())
    e("request_conflict", "admit", 1, 1, **gate.first(COUNT=201))
    e("already_triggered", "admit", 1, 2, **gate.first())
    e("busy", "admit", 1, 2)
    receipt = e("active", "read", 1, 1)
    assert receipt["base_revision"] is None and int(receipt["cutoff_ns"]) >= gate.now
    claim = e("claimed", "claim", 1, 1)
    assert claim["cutoff_ns"] == receipt["cutoff_ns"] and claim["completed"] == 0
    lease = claim["lease"]
    e("busy", "claim", 1, 1)
    e("out_of_order", "checkpoint", 1, 1, LEASE=lease, STAGE="load",
      EVIDENCE=json.dumps({"inputs_hash": "a" * 64}))
    e("invalid_evidence", "checkpoint", 1, 1, LEASE=lease, EVIDENCE=json.dumps({"profile": "x" * 65536}))
    e("checkpointed", "checkpoint", 1, 1, LEASE=lease, EVIDENCE='{"source":"fixture-profile"}')
    e("replayed", "checkpoint", 1, 1, LEASE=lease, EVIDENCE='{"source":"fixture-profile"}')
    e("checkpoint_conflict", "checkpoint", 1, 1, LEASE=lease, EVIDENCE='{"source":"conflict"}')
    e("renewed", "renew", 1, 1, LEASE=lease)
    e("released", "release", 1, 1, LEASE=lease)
    e("fenced", "checkpoint", 1, 1, LEASE=lease)

    with gate.held(1, 1, "arrange") as finish_old:
        assert len(e("active", "read", 1, 1)["stages"]) == 5
        e("busy", "pipeline", 1, 1)
        gate.expire_lease(1)
        with gate.held(1, 1, "before_publication") as finish_new:
            assert finish_old() == {"status": "fenced", "blocked_stage": "arrange"}
            assert finish_new() == {"status": "apply", "executed": ["arrange", "execute", "fill"]}

    stored = e("finished", "read", 1, 1)
    assert stored["cutoff_ns"] == receipt["cutoff_ns"] and stored["base_revision"] is None
    assert len(stored["stages"]) == 9 and stored["stages"][8]["revision"] == "1"
    e("finished", "pipeline", 1, 1)
    assert gate.revisions(1) == "1"
    assert gate.db.query(f"SELECT actor_id FROM dashboard_changelog WHERE project_id = 1") == "run_" + key(1)
    gate.db.query(DATABASE["scoped"](f"""
        SELECT public.dashboard_publish_revision(1, 1, '{{"spec_version":1,"pages":[],"items":[]}}',
           'agent', 'run_{key(1)}', 'first_structured_events', 'Fixture duplicate', '[]')
    """), role="bind_worker", error="23505")
    assert gate.revisions(1) == "1"
    assert stored["stages"][6]["dropped"] == [{"candidate": "c01", "reason": "no_data"}]
    print("PASS stable admission, ordered bounded evidence, two native attempts, fenced handoff and replay")


def verify_authorities(gate):
    e = gate.expect
    e("not_due", "admit", 2, 1, **gate.schema(count=99))
    e("not_due", "admit", 2, 1, **gate.schema(first=300, last=5))
    forced = gate.schema(first=361, last=1, KNOWN="yes")
    e("admitted", "admit", 2, 1, **forced)
    with gate.held(2, 1, "before_publication") as complete:
        assert gate.editor_publish(2) == "1"
        assert complete()["status"] == "stale_revision"
    e("already_triggered", "admit", 2, 2, **forced)
    assert gate.revisions(2) == "1"
    e("scope_denied", "read", 2, 1, ORG=org(1))
    gate.db.query("SELECT * FROM dashboard_runs", role="bind_worker", error="42501")

    e("admitted", "admit", 3, 1, **gate.first())
    with gate.held(3, 1, "before_publication") as complete:
        gate.policy(3, "suggest_only")
        gate.policy(3, "automatic")
        assert complete()["status"] == "suggest"
    assert gate.revisions(3) == "0"
    stored = e("finished", "read", 3, 1)
    assert stored["autoplay"] == "automatic" and stored["policy_epoch"] == "0"
    assert stored["stages"][8]["evidence"]["applied_patches"] == []

    gate.policy(4, "off", False, ACTOR=MEMBER)
    gate.policy(4, "off")
    e("policy_off", "admit", 4, 1, **gate.first())
    e("actor_denied", "admit", 4, 1, ACTOR=key(99))
    e("admitted", "admit", 4, 1, ACTOR=MEMBER)
    e("suggest", "pipeline", 4, 1)
    gate.policy(4, "suggest_only")
    e("admitted", "admit", 4, 2, **gate.first(FIRST_NS=gate.now - 11 * MINUTE, COUNT=1, TYPES=0))
    gate.policy(4, "automatic")
    e("suggest", "pipeline", 4, 2)
    assert gate.revisions(4) == "0" and e("finished", "read", 4, 2)["autoplay"] == "suggest_only"

    e("admitted", "admit", 4, 3, **gate.schema())
    with gate.held(4, 3, "before_publication") as complete:
        gate.policy(4, "off")
        assert complete()["status"] == "policy_off"
    assert gate.revisions(4) == "0"
    print("PASS scope, live revision, editor admission, off, suggest-only, and policy ABA fence")


def verify_quotas_and_cadence(gate):
    e = gate.expect
    for number in range(1, 5):
        e("admitted", "admit", 5, number, **gate.schema(first=100 - number, last=100 - number))
        gate.close(5, number)
    e("already_triggered", "admit", 5, 8, **gate.schema(first=120, last=90))
    e("quota", "admit", 5, 9, **gate.schema())
    for number in range(10, 16):
        e("admitted", "admit", 5, number)
        gate.close(5, number)
    e("quota", "admit", 5, 16)
    gate.db.query("UPDATE dashboard_runs SET admitted_at = clock_timestamp() - interval '61 minutes' "
                  "WHERE project_id = 5 AND trigger = 'user_request'")
    e("admitted", "admit", 5, 16)
    gate.close(5, 16)
    e("quota", "admit", 5, 9, **gate.schema())
    gate.db.query("UPDATE dashboard_runs SET admitted_at = clock_timestamp() - interval '25 hours' "
                  "WHERE project_id = 5 AND trigger = 'schema_change'")
    e("admitted", "admit", 5, 9, **gate.schema())

    with ThreadPoolExecutor(max_workers=2) as executor:
        pending = [executor.submit(gate.call, "admit", 6, n) for n in (1, 2)]
        statuses = [call.result()["status"] for call in pending]
    assert sorted(statuses) == ["admitted", "busy"], statuses
    gate.close(6, statuses.index("admitted") + 1)
    e("admitted", "admit", 6, 3, SIGNAL="weekly", VIEW_NS=gate.now)
    e("apply", "pipeline", 6, 3)
    weekly_receipt = e("finished", "read", 6, 3)
    weekly_position = int(weekly_receipt["stages"][1]["position_ns"])
    assert 0 <= int(weekly_receipt["cutoff_ns"]) - weekly_position < 7 * DAY, weekly_receipt
    e("already_triggered", "admit", 6, 4, SIGNAL="weekly", VIEW_NS=gate.now)
    gate.db.query(f"UPDATE dashboard_runs SET signal_position = {weekly_position - 7 * DAY} "
                  "WHERE project_id = 6 AND trigger = 'weekly_review'")
    e("admitted", "admit", 6, 4, SIGNAL="weekly", VIEW_NS=gate.now)
    gate.close(6, 4)

    e("admitted", "admit", 7, 1, SIGNAL="weekly", VIEW_NS=gate.now - 15 * DAY)
    assert gate.call("pipeline", 7, 1, BAD_FINISH="yes") == {
        "error": "dashboard run finish refused: invalid_evidence"
    }
    assert gate.revisions(7) == "0"
    gate.expire_lease(7)
    with gate.held(7, 1, "publication") as complete, ThreadPoolExecutor(max_workers=2) as executor:
        waiter = executor.submit(gate.policy, 7, "off")
        editor = executor.submit(gate.editor_publish, 7, error="55000")
        gate.wait(lambda: gate.db.query("""
            SELECT count(*) FROM pg_stat_activity
            WHERE usename = 'bind_api' AND cardinality(pg_blocking_pids(pid)) > 0
        """) == "2")
        assert complete() == {"status": "apply", "executed": []}
        waiter.result(timeout=8)
        editor.result(timeout=8)
    monthly_receipt = e("finished", "read", 7, 1)
    position = int(monthly_receipt["stages"][1]["position_ns"])
    assert 0 <= int(monthly_receipt["cutoff_ns"]) - position <= 31 * DAY, monthly_receipt
    gate.policy(7, "automatic")
    e("already_triggered", "admit", 7, 2, SIGNAL="weekly")
    gate.db.query(f"UPDATE dashboard_runs SET signal_position = {position - 7 * DAY} "
                  "WHERE project_id = 7 AND trigger = 'weekly_review'")
    e("not_due", "admit", 7, 2, SIGNAL="weekly")
    assert gate.revisions(7) == "1"
    print("PASS four automatic and six manual admissions, weekly/monthly cadence, and locked publication rollback")


def verify_registry_and_deletion(gate):
    e = gate.expect
    assert gate.editor_publish(8) == "1"
    e("not_due", "admit", 8, 1, SIGNAL="break", LAST_NS=gate.now - 4 * MINUTE)
    e("not_due", "admit", 8, 1, SIGNAL="break", LAST_NS=gate.now - 6 * MINUTE, BROKEN="itm_missing")
    e("admitted", "admit", 8, 1, SIGNAL="break", LAST_NS=gate.now - 6 * MINUTE)
    e("apply", "pipeline", 8, 1, EXPECT_BUDGET="break")
    assert e("finished", "read", 8, 1)["base_revision"] == "1"
    e("already_triggered", "admit", 8, 2, SIGNAL="break", LAST_NS=gate.now - 6 * MINUTE)
    e("admitted", "admit", 8, 2)
    with gate.held(8, 2, "before_publication") as complete:
        gate.db.query(DATABASE["scoped"](f"""
            SELECT public.deletion_append_request(8, '{key(300)}',
                '{{"kind":"record_ids"}}'::jsonb, ARRAY[7]::public.event_rec_seq[])
        """, project=8), role="bind_worker")
        assert complete()["status"] == "deletion_changed"
    assert e("deletion_changed", "read", 8, 1) == {"status": "deletion_changed"}
    e("admitted", "admit", 8, 3)
    gate.db.query(DATABASE["scoped"](f"""
        SELECT public.deletion_append_request(8, '{key(301)}', '{{"kind":"project"}}')
    """, project=8), role="bind_worker")
    e("deletion_changed", "claim", 8, 3)
    e("deletion_changed", "admit", 8, 4)
    gate.db.query("DELETE FROM projects WHERE id = 8")
    assert gate.db.query("SELECT count(*) FROM dashboard_runs WHERE project_id = 8") == "0"
    print("PASS scoped registry repair budget, deletion epoch, tombstone and project cascade")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-runs-") as directory:
        scratch = Path(directory)
        package = scratch / "mesh"
        shutil.copytree(HERE / "mesh", package)
        (package / "mesh.toml").write_text(
            (package / "mesh.toml").read_text().replace('"../.."', json.dumps(str(HERE.parent)))
        )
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
                       'fixture-' || n, 'Fixture ' || n FROM generate_series(3, 8) AS n;
                INSERT INTO projects (org_id, slug, name)
                SELECT id, slug, name FROM organizations WHERE slug LIKE 'fixture-%' ORDER BY id;
                INSERT INTO users (id) VALUES ('{OWNER}'), ('{MEMBER}');
                INSERT INTO memberships (org_id, user_id, role)
                SELECT id, '{OWNER}'::uuid, 'owner' FROM organizations
                UNION ALL SELECT id, '{MEMBER}'::uuid, 'member' FROM organizations;
            """)
            print("PostgreSQL", db.query("SHOW server_version"), flush=True)
            gate = Gate(db, binary, scratch)
            verify_replay(gate)
            verify_authorities(gate)
            verify_quotas_and_cadence(gate)
            verify_registry_and_deletion(gate)


if __name__ == "__main__":
    main()
