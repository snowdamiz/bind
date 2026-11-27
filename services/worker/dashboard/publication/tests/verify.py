#!/usr/bin/env python3
"""Exercise the production dashboard publication and suggestion replay boundaries."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
EXECUTION = runpy.run_path(str(HERE.parent.parent / "execution/tests/verify.py"))
SAVE = EXECUTION["SAVE"]
OWNER = "10000000-0000-0000-0000-000000000001"
EMPTY = {"spec_version": 1, "pages": [], "items": []}
STAGES = {1: {}, 3: {"inputs_hash": "a" * 64}, 4: {"candidates": []}, 5: {"scores": []},
          6: {"model_output": None}, 7: {"dropped": []}, 8: {"dropped": []}}


def uuid(number):
    return f"f0000000-0000-0000-0000-{number:012d}"


def key(label):
    return sha256(label.encode()).hexdigest()


def payload(value):
    return DATABASE["payload"](value)


class Gate:
    def __init__(self, db, binary, work, endpoint):
        self.db, self.binary, self.work, self.endpoint = db, binary, work, endpoint
        self.orgs = dict(zip(range(1, 10), db.query("SELECT org_id FROM projects ORDER BY id").splitlines()))

    def sql(self, project, sql, role="bind_worker"):
        assert role in ("bind_worker", "bind_api")
        return self.db.query(f"SET LOCAL bind.org_id = '{self.orgs[project]}'; "
                             f"SET LOCAL bind.project_id = '{project}'; {sql}", role=role)

    def begin(self, project, run, trigger="first_structured_events", *, broken=None, checkpoint=True):
        before = "(extract(epoch FROM clock_timestamp() - interval '40 minutes') * 1e9)::bigint"
        signal = {
            "first_structured_events": f"jsonb_build_object('first_event_ns', {before}, "
                                       "'published_event_types', 3, 'total_events', 200)",
            "schema_change": f"jsonb_build_object('first_change_ns', {before}, 'last_change_ns', {before}, "
                             "'change', 'known_semantic', 'event_count', 100)",
            "registry_break": f"jsonb_build_object('last_break_ns', {before}, 'broken_items', jsonb_build_array('{broken}'))",
            "weekly_review": "'{}'::jsonb",
        }[trigger]
        assert self.sql(project, f"SELECT dashboard_run_admit({project}, '{run}', '{trigger}', NULL, {signal})") == "admitted"
        if not checkpoint:
            return
        lease = self.step(project, run, "claim")["lease"]
        for stage, value in STAGES.items():
            assert self.step(project, run, "checkpoint", lease, stage, payload(value))["status"] == "checkpointed"
        assert self.step(project, run, "release", lease)["status"] == "released"

    def step(self, project, run, operation, lease=None, stage="NULL", evidence="NULL"):
        token = f"'{lease}'" if lease else "NULL"
        return json.loads(self.sql(project, f"SELECT dashboard_run_step({project}, '{run}', "
                                   f"'{operation}', {token}, {stage}, {evidence}, NULL)"))

    def policy(self, project, mode):
        assert self.sql(project, f"SELECT dashboard_set_autoplay({project}, '{OWNER}', '{mode}')", role="bind_api") == "t"

    def snapshot(self, project):
        return json.loads(self.db.query(f"""
            SELECT snapshot FROM dashboard_revisions AS revision
            JOIN dashboards AS live ON live.project_id = revision.project_id AND live.head_revision = revision.revision
            WHERE live.project_id = {project}
        """) or json.dumps(EMPTY))

    def save(self, project, base=None):
        expected = "NULL" if base is None else str(base)
        snapshot = {"spec_version": 1, "pages": [{"id": "pg_Orders", "title": "Orders",
                    "icon": "overview", "sections": [],
                    "ownership": {"origin": "agent", "pinned": False, "user_modified": []}}], "items": []}
        return self.sql(project, f"SELECT dashboard_publish_revision({project}, {expected}, {payload(snapshot)}, "
                        f"'user', '{OWNER}', 'manual_edit', 'Fixture edit', '[]')", role="bind_api")

    def counts(self, project):
        return tuple(map(int, self.db.query(f"""
            SELECT (SELECT count(*) FROM dashboard_revisions WHERE project_id = {project}),
                   (SELECT count(*) FROM dashboard_suggestions WHERE project_id = {project}),
                   (SELECT count(*) FROM dashboard_runs WHERE project_id = {project} AND status = 'finished')
        """).split("|")))

    def args(self, project, run, command, **overrides):
        role = "bind_api" if command == "accept" else "bind_worker"
        base = self.work / f"base-{project}-{run}.json"
        base.write_text(json.dumps(self.snapshot(project)))
        return os.environ | dict(DB=self.db.url(role, "bind_test"), PROJECT=str(project), RUN=run,
                                 ORG=self.orgs[project], OWNER=OWNER, BASE=str(base), COMMAND=command,
                                 CLICKHOUSE=self.endpoint if project in (1, 2) else "") | overrides

    @staticmethod
    def result(exit_code, stdout, stderr):
        assert exit_code == 0, (stdout, stderr)
        return json.loads(stdout)

    def native(self, project, run, command="publish", **settings):
        result = subprocess.run([self.binary], env=self.args(project, run, command, **settings),
                                text=True, capture_output=True, timeout=20)
        return self.result(result.returncode, result.stdout, result.stderr)

    @contextmanager
    def hold(self, project, run, **settings):
        ready = self.work / f"ready-{project}-{run}"
        release = self.work / f"release-{project}-{run}"
        env = self.args(project, run, "publish", READY=str(ready), RELEASE=str(release), **settings)
        with subprocess.Popen([self.binary], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as process:
            try:
                self.wait(ready.exists, process)

                def resume():
                    release.touch(exist_ok=True)
                    out, err = process.communicate(timeout=15)
                    return self.result(process.returncode, out, err)

                yield release, resume
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate()

    @staticmethod
    def wait(probe, process=None):
        deadline = time.monotonic() + 6
        while not probe():
            assert process is None or process.poll() is None, process.communicate()
            assert time.monotonic() < deadline, "fixture did not reach its lock barrier"
            time.sleep(0.02)

    def inbox(self, project):
        return json.loads(self.sql(project, f"SELECT dashboard_read_suggestions({project}, '{OWNER}')", role="bind_api"))

    def accept(self, project, run, offer, **settings):
        head = offer["expected_revision"]
        expected = "NULL" if head is None else head
        receipt = json.loads(self.sql(project, f"SELECT dashboard_prepare_suggestion_acceptance({project}, "
                                     f"'{OWNER}', '{offer['id']}', {expected})", role="bind_api"))
        assert receipt["status"] == "ready", receipt
        assert receipt["run"] == run and receipt["patch"] == offer["patch"], receipt
        path = self.work / f"offer-{project}.json"
        path.write_text(json.dumps(receipt))
        return self.native(project, run, command="accept", OFFER=str(path),
                           SUGGESTION=offer["id"], EXPECTED=head or "", **settings)

    def metadata(self, project, revision):
        return json.loads(self.db.query(
            f"SELECT applied FROM dashboard_revision_suppression_metadata "
            f"WHERE project_id = {project} AND revision = {revision}"))


def candidate(label):
    draft = EXECUTION["candidate"](label, env=label)
    return draft | {"env": label, "archetype": f"sales_{label}"}


def verify_automatic(gate):
    run = uuid(1)
    gate.begin(1, run, "schema_change")
    inputs = json.dumps([candidate(name) for name in ("first", "second", "third", "fourth")])
    result = gate.native(1, run, PLAN="candidates", CANDIDATES=inputs, REPLAY="yes")
    assert "first" in result, result
    committed = result["first"]
    assert committed == result["replay"] | {"status": "committed"}, result
    assert committed["revision"] == 1 and gate.counts(1) == (1, 1, 1), result
    assert committed["evidence"]["suggested"] == 1 and committed["evidence"]["rejected_offers"] == [], result
    snapshot = gate.snapshot(1)
    items = snapshot["items"]
    assert len(items) == 3, snapshot
    for item, draft in zip(items, json.loads(inputs)):
        assert item["query"] == draft["query"] and item["validation"]["queries"], item
    page, = snapshot["pages"]
    section, = page["sections"]
    changes = committed["evidence"]["applied_patches"]
    assert [entry["op"] for entry in changes] == ["add_page", "add_section"] + ["add_item"] * 3
    for item, entry, name in zip(items, changes[2:], ("first", "second", "third")):
        assert entry["page"] == page["id"] and entry["section"] == section["id"] and entry["item"] == item["id"]
        assert entry["candidate_key"] == key(name) and entry["archetype"] == f"sales_{name}"
    changelog = json.loads(gate.db.query("""
        SELECT to_jsonb(entry) FROM dashboard_changelog AS entry WHERE project_id = 1 AND revision = 1
    """))
    assert changelog["changes"] == changes and changelog["suggested"] == 1
    assert changelog["actor_id"] == f"run_{run}" and changelog["trigger"] == "schema_change"
    stored = gate.step(1, run, "read")["stages"][8]
    assert stored == {"revision": "1", "evidence": committed["evidence"]}, stored
    assert gate.metadata(1, 1) == [
        {field: entry[field] for field in ("op", "item", "candidate_key", "archetype")} for entry in changes[2:]
    ]
    offer, = gate.inbox(1)
    assert offer["expected_revision"] == offer["patch"]["base_revision"] == "1"
    assert [entry["op"] for entry in offer["patch"]["ops"]] == ["add_item"]
    assert offer["patch"]["ops"][0]["section"] == section["id"]
    assert gate.accept(1, run, offer) == {"status": "accepted", "revision": "2"}
    assert gate.snapshot(1)["items"][3]["query"] == candidate("fourth")["query"]
    assert gate.metadata(1, 2)[0]["candidate_key"] == key("fourth")
    print("PASS automatic budget, exact checked queries and candidate evidence, accepted overflow on the effective head", flush=True)

    repair = uuid(2)
    target = items[0]["id"]
    gate.begin(1, repair, "registry_break", broken=target)
    fixed = gate.native(1, repair, PLAN="repair", ITEM=target, CANDIDATES=json.dumps([candidate("repair")]))
    assert fixed["status"] == "committed" and fixed["revision"] == 3, fixed
    assert gate.snapshot(1)["items"][0]["query"] == candidate("repair")["query"]
    assert gate.metadata(1, 3) == [
        {"op": "replace_item", "item": target, "candidate_key": key("repair"), "archetype": "sales_repair"},
        {"op": "rename", "target_kind": "item", "target_id": target, "title": "Repaired sales"},
    ]

    rename = uuid(3)
    gate.begin(1, rename, "weekly_review")
    renamed = gate.native(1, rename, PLAN="rename", PAGE=page["id"])
    assert renamed.get("revision") == 4, renamed
    assert gate.snapshot(1)["pages"][0]["title"] == "Published heading"
    assert renamed["evidence"]["applied_patches"] == [
        {"op": "set_text", "index": 1, "page": page["id"], "rename_to": "Published heading"}
    ]
    assert gate.metadata(1, 4) == [
        {"op": "rename", "target_kind": "page", "target_id": page["id"], "title": "Published heading"}
    ]
    print("PASS exact replacement binding, final item and page titles, and collapsed repeated rename evidence", flush=True)


def verify_suggest_only(gate):
    project, run = 2, uuid(20)
    gate.policy(project, "suggest_only")
    gate.begin(project, run)
    draft = candidate("suggest")
    draft["query"]["measures"] = [{"name": "events", "agg": "count"}]
    result = gate.native(project, run, PLAN="candidates", CANDIDATES=json.dumps([draft]), LOW_SCORE="yes", REPLAY="yes")
    assert "first" in result, result
    committed = result["first"]
    assert committed == result["replay"] | {"status": "committed"}, result
    assert committed["revision"] is None and committed["evidence"]["mode"] == "suggest", result
    assert committed["evidence"]["applied_patches"] == [] and committed["evidence"]["suggested"] == 1, committed
    assert gate.counts(project) == (0, 1, 1)
    offer, = gate.inbox(project)
    assert offer["expected_revision"] is None and offer["patch"]["base_revision"] is None
    assert [entry["op"] for entry in offer["patch"]["ops"]] == ["add_page", "add_section", "add_item"]
    assert offer["score"] == 0.4
    assert gate.accept(project, run, offer) == {"status": "accepted", "revision": "1"}
    assert gate.snapshot(project)["items"][0]["query"] == draft["query"]
    print("PASS suggest-only commits one reviewable blank-slate offer and changes the dashboard only on acceptance", flush=True)


def verify_races(gate):
    for project, action, statuses in [
        (4, lambda p, _: gate.save(p), "stale_revision"),
        (5, lambda p, r: takeover(gate, p, r), "fenced"),
        (6, lambda p, _: gate.sql(p, f"""
            SELECT deletion_append_request({p}, '{uuid(60)}', '{{"kind":"record_ids"}}',
              ARRAY[6]::public.event_rec_seq[])
        """), "deletion_changed"),
        (7, lambda p, _: gate.policy(p, "off"), "policy_off"),
        (8, lambda p, _: (gate.policy(p, "suggest_only"), gate.policy(p, "automatic")), "committed"),
    ]:
        run = uuid(project * 10)
        gate.begin(project, run)
        with gate.hold(project, run) as (_, resume):
            action(project, run)
            result = resume()
        assert result["status"] == statuses, result
        if project == 8:
            assert result.get("revision") is None and result["evidence"]["suggested"] == 1, result
            assert gate.counts(project) == (0, 1, 1)
            assert gate.inbox(project)[0]["expected_revision"] is None
        else:
            assert gate.counts(project) == (int(project == 4), 0, 0)
    project, run = 9, uuid(91)
    prior = gate.counts(project)
    gate.begin(project, run, "schema_change")
    with gate.hold(project, run) as (_, resume):
        gate.db.query("INSERT INTO registry_event_types (project_id,id,name) VALUES (9,'evt_Race','Registry race')")
        assert resume() == {"status": "registry_changed"}
    assert gate.counts(project) == prior
    print("PASS head, registry, lease takeover, deletion, off and policy ABA races after validation", flush=True)


def takeover(gate, project, run):
    gate.db.query(f"UPDATE dashboard_runs SET lease_until = clock_timestamp() - interval '1 second' "
                  f"WHERE project_id = {project} AND id = '{run}'")
    assert gate.step(project, run, "claim")["status"] == "claimed"


def verify_lock_and_rollback(gate):
    project, run = 3, uuid(30)
    assert gate.save(project) == "1"
    gate.begin(project, run, "schema_change")
    rejected = gate.native(project, run, PLAN="mixed", BAD_SNAPSHOT="yes")
    assert "validated snapshot does not match" in rejected["error"], rejected
    lease = gate.db.query(f"SELECT lease_token FROM dashboard_runs WHERE project_id = {project}")
    assert gate.step(project, run, "release", lease)["status"] == "released"
    assert gate.counts(project) == (1, 0, 0)
    gate.db.query("""
        CREATE FUNCTION fail_publication_finish() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF NEW.project_id = 3 AND NEW.status = 'finished' THEN
            IF NOT EXISTS (SELECT FROM public.dashboard_revisions WHERE project_id = 3 AND revision = 2)
               OR NOT EXISTS (SELECT FROM public.dashboard_suggestions WHERE project_id = 3 AND run_id = NEW.id) THEN
              RAISE EXCEPTION 'fixture expected staged offers and a revision already present';
            END IF;
            RAISE EXCEPTION 'fixture rejected the final receipt';
          END IF;
          RETURN NEW;
        END $$;
        CREATE TRIGGER fail_publication_finish BEFORE UPDATE ON dashboard_runs
        FOR EACH ROW EXECUTE FUNCTION fail_publication_finish();
    """)
    with gate.hold(project, run, PLAN="mixed") as (release, resume):
        with subprocess.Popen(gate.db.psql("bind_test_admin", "bind_test"),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as locker:
            try:
                locker.stdin.write(f"BEGIN; SELECT pg_advisory_xact_lock(20261127, {project - 2147483648});\n"
                                   "\\echo locked\n")
                locker.stdin.flush()
                assert next(line for line in locker.stdout if line.strip()) == "locked\n"
                with ThreadPoolExecutor(max_workers=1) as thread:
                    waiting = thread.submit(resume)
                    try:
                        gate.wait(lambda: gate.db.query("""
                            SELECT count(*) FROM pg_stat_activity
                            WHERE usename = 'bind_worker' AND wait_event = 'advisory'
                              AND query LIKE '%dashboard_run_step%'
                        """) == "1")
                        assert release.exists() and not waiting.done()
                        assert gate.counts(project) == (1, 0, 0)
                    finally:
                        locker.stdin.write("COMMIT;\n\\q\n")
                        locker.stdin.flush()
                        locker.wait(timeout=5)
                    failed = waiting.result()
                    assert "fixture rejected the final receipt" in failed["error"], failed
            finally:
                if locker.poll() is None:
                    locker.kill()
                    locker.wait(timeout=5)
    assert gate.counts(project) == (1, 0, 0)
    assert gate.db.query("SELECT count(*) FROM dashboard_changelog WHERE project_id = 3") == "1"
    gate.db.query("DROP TRIGGER fail_publication_finish ON dashboard_runs; DROP FUNCTION fail_publication_finish()")
    lease = gate.db.query(f"SELECT lease_token FROM dashboard_runs WHERE project_id = {project}")
    assert gate.step(project, run, "release", lease)["status"] == "released"
    wrong = gate.native(project, run, PLAN="mixed", BAD_BASE="yes")
    assert "base snapshot does not match" in wrong["error"], wrong
    lease = gate.db.query(f"SELECT lease_token FROM dashboard_runs WHERE project_id = {project}")
    assert gate.step(project, run, "release", lease)["status"] == "released"
    result = gate.native(project, run, PLAN="mixed")
    assert result.get("revision") == 2 and result["evidence"]["suggested"] == 1, result
    assert gate.counts(project) == (2, 1, 1)
    print("PASS held project lock, exact base and validation checks, late finish rollback, and successful retry", flush=True)



def verify_suppression_and_noop(gate):
    run = uuid(4)
    gate.begin(1, run, "schema_change")
    drafts = json.dumps([candidate(name) for name in ("suppressed", "survivor")])
    before = gate.counts(1)
    with gate.hold(1, run, PLAN="candidates", CANDIDATES=drafts) as (_, resume):
        gate.db.query(f"""
            INSERT INTO dashboard_suppressions (project_id, candidate_key, expires_at)
            VALUES (1, '{key("suppressed")}', 'infinity')
        """)
        stale = resume()
    assert "validated snapshot does not match" in stale["error"], stale
    assert gate.counts(1) == before
    lease = gate.db.query(f"SELECT lease_token FROM dashboard_runs WHERE id = '{run}'")
    assert gate.step(1, run, "release", lease)["status"] == "released"
    result = gate.native(1, run, PLAN="candidates", CANDIDATES=drafts)
    assert result.get("revision") == 5 and result["evidence"]["dropped"] == [
        {"index": 2, "reason": "candidate_rejected"}
    ], result
    assert [entry["candidate_key"] for entry in gate.metadata(1, 5)] == [key("survivor")]

    project, run = 9, uuid(90)
    assert gate.save(project) == "1"
    gate.begin(project, run, "weekly_review")
    result = gate.native(project, run, PLAN="round_trip_rename")
    assert result["status"] == "committed" and result["revision"] is None, result
    assert result["evidence"]["applied_patches"] == [] and gate.counts(project) == (1, 0, 1), result
    print("PASS late candidate suppression requires revalidation and net-zero renames publish no revision", flush=True)


def seed(db, clickhouse, now):
    SAVE["seed_registry"](db)
    ids = EXECUTION["seed_parser"](db)
    client = SAVE["CHClient"](clickhouse, user="default", password="")
    timestamp = datetime.fromtimestamp(now - 2 * 86_400, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    rows = [dict(project_id=1, event_id=ids[0], template_id=ids[1], parser_version=1, env=name,
                 ts=timestamp, ingest_ts=timestamp, rec_seq=1000 + i, retention_days=396, i01=i + 10)
            for i, name in enumerate(("first", "second", "third", "fourth", "repair", "suppressed", "survivor"))]
    second_event = int(db.query("SELECT storage_id FROM registry_event_types WHERE project_id = 2 AND id = 'evt_Sales'"))
    rows.append(dict(rows[0], project_id=2, event_id=second_event, env="suggest", rec_seq=1100))
    client.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="save_seed")
    db.query(f"""
        INSERT INTO organizations (slug, name)
        SELECT 'publication-' || n, 'Publication ' || n FROM generate_series(3, 9) AS n;
        INSERT INTO projects (org_id, slug, name)
        SELECT id, slug, name FROM organizations WHERE slug LIKE 'publication-%' ORDER BY slug;
        INSERT INTO users (id) VALUES ('{OWNER}');
        INSERT INTO memberships (org_id, user_id, role) SELECT id, '{OWNER}', 'owner' FROM organizations;

        CREATE FUNCTION assert_publication_lock() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF session_user = 'bind_worker' AND NOT EXISTS (
              SELECT FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid() AND granted
                AND classid = 20261127 AND objid::bigint = ((NEW.project_id - 2147483648) & 4294967295)
                AND objsubid = 2
          ) THEN
            RAISE EXCEPTION 'publication attempted a write before the project fence';
          END IF;
          RETURN NEW;
        END $$;
        CREATE TRIGGER assert_revision_lock BEFORE INSERT ON dashboard_revisions
            FOR EACH ROW EXECUTE FUNCTION assert_publication_lock();
        CREATE TRIGGER assert_suggestion_lock BEFORE INSERT ON dashboard_suggestions
            FOR EACH ROW EXECUTE FUNCTION assert_publication_lock();
    """)


def main():
    now = int(time.time())
    meshc = os.environ.get("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-dashboard-publication-") as directory:
        work = Path(directory)
        package = work / "mesh"
        package.mkdir()
        (package / "main.mpl").write_text((HERE / "mesh/main.mpl").read_text())
        manifest = (HERE / "mesh/mesh.toml").read_text()
        manifest = re.sub(r'path = "([^"]+)"', lambda match: "path = " +
                          json.dumps(str((HERE / "mesh" / match[1]).resolve())), manifest)
        (package / "mesh.toml").write_text(manifest)
        binary = work / "publication-fixture"
        subprocess.run([meshc, "build", str(package), "-o", str(binary)], check=True, timeout=180)
        with DATABASE["PinnedPostgres"]() as db, SAVE["clickhouse"](datetime.fromtimestamp(now, timezone.utc)) as ch:
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            seed(db, ch, now)
            gate = Gate(db, binary, work, ch)
            verify_automatic(gate)
            verify_suppression_and_noop(gate)
            verify_suggest_only(gate)
            verify_lock_and_rollback(gate)
            verify_races(gate)


if __name__ == "__main__":
    main()
