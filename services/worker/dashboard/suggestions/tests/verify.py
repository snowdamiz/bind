#!/usr/bin/env python3
"""Exercise the dashboard suggestions transaction with the deployed roles."""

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
MIGRATION = "20261127082000_dashboard_suggestions"
OWNER = "10000000-0000-0000-0000-000000000001"
VIEWER = "10000000-0000-0000-0000-000000000002"
PATCH = {"ops": [{"op": "add_page", "ref": "p1", "title": "Orders", "icon": "overview"}]}
SNAPSHOT = {"spec_version": 1, "pages": [{"id": "pg_Orders", "title": "Orders", "sections": []}], "items": []}
CHANGES = [{"op": "add_page", "page": "pg_Orders"}]
STAGES = {
    1: {}, 3: {"inputs_hash": "a" * 64}, 4: {"candidates": []}, 5: {"scores": []},
    6: {"model_output": None}, 7: {"dropped": []}, 8: {"dropped": []},
}


def payload(value):
    return "'" + json.dumps(value).replace("'", "''") + "'::jsonb"


def uuid(value):
    return f"f0000000-0000-0000-0000-{value:012d}"


def offer(number):
    return dict(patch=PATCH, candidate_keys=[f"{number:064x}"], reason=f"Order volume option {number}", score=0.75)


class Gate:
    def __init__(self, db, binary):
        self.db, self.binary = db, binary

    def scoped(self, sql, project=1, role="bind_worker", **options):
        return self.db.query(DATABASE["scoped"](sql, project=project), role=role, **options)

    def native(self, command, **options):
        role = "bind_worker" if command in ("stage", "suppressed") else "bind_api"
        env = dict(DB=self.db.url(role, "bind_test"), COMMAND=command, USER_ID=OWNER)
        result = subprocess.run([self.binary], env=os.environ | env | {key: str(value) for key, value in options.items()},
                                capture_output=True, text=True, timeout=10)
        assert result.returncode == 0, (command, result.stdout, result.stderr)
        return json.loads(result.stdout)

    def begin(self, number, project=1, automatic=False, checkpoint=True):
        run = uuid(number)
        signal = "'user_request', '" + OWNER + "', '{}'::jsonb"
        if automatic:
            signal = ("'first_structured_events', NULL, jsonb_build_object('total_events', 200, "
                      "'published_event_types', 3, 'first_event_ns', "
                      "(extract(epoch FROM now() - interval '1 second') * 1000000000)::bigint)")
        assert self.scoped(f"SELECT dashboard_run_admit({project}, '{run}', {signal})", project) == "admitted"
        claim = json.loads(self.scoped(f"SELECT dashboard_run_step({project}, '{run}', 'claim', NULL, NULL, NULL, NULL)", project))
        assert claim["status"] == "claimed", claim
        lease = claim["lease"]
        if checkpoint:
            for stage, evidence in STAGES.items():
                assert self.scoped(f"SELECT dashboard_run_step({project}, '{run}', 'checkpoint', '{lease}', "
                                   f"{stage}, {payload(evidence)}, NULL) ->> 'status'", project) == "checkpointed"
        return run, lease

    def stage(self, run, lease, proposals, project=1):
        return f"SELECT dashboard_stage_suggestions({project}, '{run}', '{lease}', {payload(proposals)})"

    def finish(self, run, lease, project=1, revision="NULL"):
        changes = [] if revision == "NULL" else CHANGES
        return (f"SELECT dashboard_run_step({project}, '{run}', 'finish', '{lease}', NULL, "
                f"{payload({'applied_patches': changes})}, {revision}) ->> 'status'")

    def offer_batch(self, number, proposals, expected):
        run, lease = self.begin(number)
        staged, finished = self.scoped(self.stage(run, lease, proposals) + "; " + self.finish(run, lease)).splitlines()
        assert json.loads(staged) == {"status": "staged", "count": expected}
        assert finished == "completed"

    def list_for(self, project):
        return json.loads(self.scoped(f"SELECT dashboard_read_suggestions({project}, '{OWNER}')", project, role="bind_api"))


def verify(gate):
    sql = gate.db.query
    assert gate.scoped(f"SELECT dashboard_set_autoplay(1, '{OWNER}', 'suggest_only')", role="bind_api") == "t"
    run, lease = gate.begin(1)
    assert json.loads(gate.scoped(gate.stage(run, uuid(999), [offer(1)]))) == {"status": "fenced"}
    gate.scoped(gate.stage(run, lease, [offer(1)]), error="55000")
    gate.scoped(gate.stage(run, lease, [offer(1), {**offer(2), "score": 0.1}]), error="22023")
    assert sql("SELECT count(*) FROM dashboard_suggestions") == "0"
    native = gate.native("stage", RUN=run, LEASE=lease, PATCH=json.dumps(PATCH), CANDIDATE=offer(1)["candidate_keys"][0])
    assert native == {"status": "staged", "count": 1}
    assert json.loads(gate.scoped(gate.stage(run, lease, [offer(1)]))) == {"status": "finished"}
    assert sql("SELECT count(*) FROM dashboard_revisions") == "0"
    first, = gate.native("list")
    assert first["expected_revision"] is None and first["patch"] == PATCH
    assert gate.native("list", USER_ID=VIEWER) is None
    assert gate.list_for(2) == []
    gate.scoped("SELECT * FROM dashboard_suggestions", role="bind_api", error="42501")
    gate.scoped(f"SELECT dashboard_dismiss_suggestion(1, '{OWNER}', '{first['id']}')", error="42501")
    assert gate.scoped(f"SELECT dashboard_read_suggestions(1, '{OWNER}')", project=2, role="bind_api") == ""
    print("PASS guarded offer commit, suggest-only leaves the dashboard empty, and inbox access is scoped")

    gate.offer_batch(2, [offer(number) for number in range(10, 20)], 9)
    assert len(gate.native("list")) == 10
    assert gate.native("dismiss", ID=first["id"], USER_ID=VIEWER) == {"status": "not_found"}
    with ThreadPoolExecutor(max_workers=2) as executor:
        assert list(executor.map(lambda _: gate.native("dismiss", ID=first["id"]), range(2))) == [
            {"status": "dismissed"}, {"status": "dismissed"},
        ]
    assert gate.native("suppressed") == {"count": 1}
    assert sql("SELECT (expires_at > now() + interval '89 days')::text FROM dashboard_suppressions") == "true"
    gate.offer_batch(3, [offer(1), offer(20), offer(21)], 1)
    inbox = gate.native("list")
    assert len(inbox) == 10 and inbox[0]["reason"] == offer(20)["reason"]
    expired = inbox[1]["id"]
    sql(f"UPDATE dashboard_suggestions SET expires_at = now() - interval '1 second' WHERE id = '{expired}'")
    assert gate.native("dismiss", ID=expired) == {"status": "not_open"}
    assert len(gate.native("list")) == 9
    gate.offer_batch(4, [offer(22)], 1)
    print("PASS ten-offer bound, priority order, expired slots, and concurrent idempotent dismissal with suppression")

    registry = int(sql("SELECT epoch FROM dashboard_registry_epochs WHERE project_id = 1"))
    deletion = int(sql("SELECT epoch FROM deletion_project_epochs WHERE project_id = 1"))
    settings = dict(ID=inbox[0]["id"], HEAD="", REGISTRY_EPOCH=registry, DELETION_EPOCH=deletion,
                    SNAPSHOT=json.dumps(SNAPSHOT), CHANGES=json.dumps(CHANGES))
    assert gate.native("accept", **(settings | {"REGISTRY_EPOCH": registry - 1})) == {"status": "stale_basis"}
    assert gate.native("accept", **(settings | {"CHANGES": "[]"})) == {"status": "invalid_publication"}
    with ThreadPoolExecutor(max_workers=2) as executor:
        assert list(executor.map(lambda _: gate.native("accept", **settings), range(2))) == [
            {"status": "accepted", "revision": "1"}, {"status": "accepted", "revision": "1"},
        ]
    assert gate.native("accept", **(settings | {"ID": inbox[2]["id"]})) == {"status": "stale_revision"}
    assert sql("SELECT actor_kind || ':' || trigger FROM dashboard_changelog WHERE project_id = 1") == "user:suggestion_accepted"
    assert sql("SELECT count(*) FROM dashboard_revisions WHERE project_id = 1") == "1"
    next_patch = {"ops": [{"op": "add_page", "ref": "p2", "title": "Returns", "icon": "overview"}]}
    gate.offer_batch(6, [{**offer(24), "patch": next_patch}], 1)
    next_offer = gate.native("list")[0]
    assert next_offer["expected_revision"] == "1" and next_offer["patch"] == next_patch
    next_snapshot = {**SNAPSHOT, "pages": SNAPSHOT["pages"] + [{"id": "pg_Returns", "title": "Returns", "sections": []}]}
    assert gate.native("accept", **(settings | {
        "ID": next_offer["id"], "HEAD": "1", "SNAPSHOT": json.dumps(next_snapshot),
        "CHANGES": json.dumps([{"op": "add_page", "page": "pg_Returns"}]),
    })) == {"status": "accepted", "revision": "2"}

    run, lease = gate.begin(5, project=2, automatic=True)
    publish = (f"SELECT dashboard_publish_revision(2, NULL, {payload(SNAPSHOT)}, 'agent', 'run_{run}', "
               f"'first_structured_events', 'Added an overview.', {payload(CHANGES)}, 1)")
    staged, revision, finished = gate.scoped("; ".join([
        gate.stage(run, lease, [offer(23)], project=2), publish, gate.finish(run, lease, project=2, revision="1"),
    ]), project=2).splitlines()
    assert json.loads(staged)["count"] == 1 and revision == "1" and finished == "completed"
    assert gate.list_for(2)[0]["expected_revision"] == "1"
    gate.scoped(f"SELECT deletion_append_request(1, '{uuid(300)}', '{{\"kind\":\"record_ids\"}}', "
                "ARRAY[7]::public.event_rec_seq[])")
    assert gate.native("list") == []
    assert gate.native("accept", **settings) == {"status": "not_found"}
    assert len(gate.list_for(2)) == 1
    print("PASS acceptance advances the expected head once, fences stale basis and deletion, and sees the automatic head")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-suggestions-") as directory:
        work = Path(directory)
        package = work / "fixture"
        shutil.copytree(HERE / "mesh", package)
        manifest = package / "mesh.toml"
        manifest.write_text(manifest.read_text().replace('"../.."', json.dumps(str(HERE.parent)))
                            .replace('"../../../runs"', json.dumps(str(HERE.parents[1] / "runs")))
                            .replace('"../../../ranking"', json.dumps(str(HERE.parents[1] / "ranking"))))
        binary = work / "gate"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=120)
        with DATABASE["POSTGRES"](work) as db:
            DATABASE["bootstrap"](db, through=MIGRATION)
            migrations = ROOT / "db/migrations/postgres"
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", migrations / f"{MIGRATION}.down.sql",
                            "-f", migrations / f"{MIGRATION}.up.sql"], check=True, timeout=20)
            db.query(f"""
                INSERT INTO users(id) VALUES ('{OWNER}'), ('{VIEWER}');
                INSERT INTO memberships (org_id, user_id, role)
                SELECT id, '{OWNER}'::uuid, 'owner' FROM organizations
                UNION ALL SELECT id, '{VIEWER}'::uuid, 'viewer' FROM organizations
            """)
            print("PostgreSQL", db.query("SHOW server_version"), flush=True)
            verify(Gate(db, binary))


if __name__ == "__main__":
    main()
