#!/usr/bin/env python3
"""Run the suppression store and its Mesh consumers against disposable PostgreSQL."""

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
SUGGESTIONS = runpy.run_path(str(HERE.parents[1] / "suggestions/tests/verify.py"))
DATABASE = SUGGESTIONS["DATABASE"]
MIGRATION = "20261127085416_dashboard_negative_signals"
OWNER, VIEWER = SUGGESTIONS["OWNER"], SUGGESTIONS["VIEWER"]
payload, uuid, offer = SUGGESTIONS["payload"], SUGGESTIONS["uuid"], SUGGESTIONS["offer"]
ORG = "00000000-0000-0000-0000-000000000001"


def key(number):
    return f"{number:064x}"


def item(name, archetype="throughput", query="count"):
    return {"id": f"itm_{name}", "title": name, "primitive": "metric_tile",
            "ownership": {"origin": "agent"}, "provenance": {"archetype": archetype},
            "query": {"measure": query}}


def snapshot(items, title="Orders", section="Overview"):
    return {"spec_version": 1, "items": items, "pages": [
        {"id": "pg_Orders", "title": title, "sections": [
            {"id": "sec_1_main", "title": section, "items": [item["id"] for item in items]},
        ]},
    ]}


def change(item, number, op="add_item"):
    return {"op": op, "item": item["id"], "candidate_key": key(number),
            "archetype": item["provenance"]["archetype"]}


def removal(item):
    return {"op": "retire_item", "item": item["id"]}


class Gate(SUGGESTIONS["Gate"]):
    def scope(self, sql, role="bind_api", project=1, org=None, user=OWNER, **options):
        actor = f"SET LOCAL bind.user_id = '{user}'; "
        return self.db.query(DATABASE["scoped"](actor + sql, project=project, org=org), role=role, **options)

    def manual(self, expected, spec, changes, project=1, **options):
        return self.scope(f"SELECT dashboard_publish_revision({project}, {expected}, {payload(spec)}, "
                          f"'user', '{OWNER}', 'manual_edit', 'Edited dashboard', {payload(changes)})",
                          project=project, **options)

    def revert(self, expected, target, spec, **options):
        return self.scope(f"SELECT dashboard_publish_user_revert(1, {expected}, {target}, {payload(spec)}, "
                          "'[]', '127.0.0.1', 'suppression gate')", **options)

    def inputs(self, candidate=999, title="Order activity", project=1, org=ORG):
        env = dict(DB=self.db.url("bind_worker", "bind_test"), PROJECT=str(project), ORG=org,
                   PROBE_KEY=key(candidate), TITLE=title, NOW=str(int(time.time())))
        result = subprocess.run([self.binary], env=os.environ | env, check=True,
                                capture_output=True, text=True, timeout=10)
        return json.loads(result.stdout)

    def automatic(self, number):
        run = uuid(number)
        assert self.scoped(f"SELECT dashboard_run_admit(1, '{run}', 'weekly_review', NULL, '{{}}')") == "admitted"
        return self.checkpoint(run)

    def checkpoint(self, run):
        claim = json.loads(self.scoped(f"SELECT dashboard_run_step(1, '{run}', 'claim', NULL, NULL, NULL, NULL)"))
        assert claim["status"] == "claimed", claim
        for stage, evidence in SUGGESTIONS["STAGES"].items():
            assert self.scoped(f"SELECT dashboard_run_step(1, '{run}', 'checkpoint', '{claim['lease']}', "
                               f"{stage}, {payload(evidence)}, NULL) ->> 'status'") == "checkpointed"
        return run, claim["lease"]

    def publish(self, attempt, expected, spec, applied, project=1):
        run, lease = attempt
        return (f"SELECT dashboard_publish_agent_revision({project}, {expected}, '{run}', '{lease}', "
                f"{payload(spec)}, 'Applied dashboard patches', '[]', 0, {payload(applied)})")


def signal_set(result):
    return {(row["kind"], row["target"]) for row in result["ranking"]}


def verify(gate):
    db = gate.db
    a, b, c = [item(name) for name in ("Alpha", "Bravo", "Charlie")]
    kept = item("Retained", "order_value")
    legacy = item("Legacy")
    legacy["provenance"]["candidate_key"] = key(70)
    assert gate.manual("NULL", snapshot([legacy]), []) == "1"
    baseline = gate.inputs()
    assert baseline == {"ranking": [], "renames": [], "ranked_keys": [key(999)], "rename_blocked": False}, baseline

    attempt = gate.automatic(1)
    initial = snapshot([legacy, a, b, c, kept])
    applied = [change(spec, number) for number, spec in enumerate([a, b, c, kept], 1)]
    publish = gate.publish(attempt, 1, initial, applied)
    finish = gate.finish(*attempt, revision="2")
    gate.scoped(gate.publish(attempt, 1, initial, [change(legacy, 70)]), error="22023")
    gate.scoped(gate.publish(attempt, 1, initial, [*applied, change(a, 5)]), error="22023")
    gate.scope(publish, error="42501")
    assert gate.scoped(f"BEGIN; {publish}; {finish}; ROLLBACK") == "2\ncompleted"
    assert db.query("SELECT head_revision FROM dashboards WHERE project_id = 1") == "1"
    assert db.query("SELECT count(*) FROM dashboard_revision_suppression_metadata") == "0"
    assert gate.scoped(f"{publish}; {finish}") == "2\ncompleted"

    # Use the existing public dismissal authority so the old and new readers share the stored deadlines.
    gate.offer_batch(2, [offer(1), offer(80)], 2)
    for suggestion in gate.list_for(1):
        assert gate.scope(f"SELECT dashboard_dismiss_suggestion(1, '{OWNER}', '{suggestion['id']}')") == "dismissed"
    dismissed = gate.inputs(80)
    assert dismissed["ranked_keys"] == []
    assert all(row["expiry"] for row in dismissed["ranking"])

    first = snapshot([b, c, kept])
    assert gate.manual(2, first, [removal(a), removal(a), removal(b), removal(legacy)]) == "3"
    after_delete = gate.inputs(1)
    assert signal_set(after_delete) == {("candidate", key(1)), ("candidate", key(80))}
    assert after_delete["ranked_keys"] == []
    assert {row["target"]: row["expiry"] for row in after_delete["ranking"]}[key(1)] == ""
    assert gate.inputs()["ranked_keys"] == [key(999)]
    gate.offer_batch(3, [offer(1), offer(80)], 0)
    assert gate.scoped("SELECT expires_at_unix FROM dashboard_read_suppressions(1) "
                       f"WHERE candidate_key = '{key(1)}'") == str(2**63 - 1)

    db.query("UPDATE dashboard_archetype_suppressions SET last_deleted_at = now() - interval '91 days'")
    assert gate.manual(3, snapshot([c, kept, a]), [removal(b)]) == "4"
    assert gate.inputs()["ranked_keys"] == [key(999)]
    assert gate.manual(4, snapshot([kept]), [removal(c), removal(a)]) == "5"
    after_pair = gate.inputs()
    assert after_pair["ranked_keys"] == []
    assert signal_set(after_pair) == {("candidate", key(n)) for n in (1, 2, 3, 80)} | {("archetype", "throughput")}
    assert db.query("SELECT expires_at - last_deleted_at = interval '2160 hours' "
                    "FROM dashboard_archetype_suppressions") == "t"
    assert gate.manual(4, snapshot([]), [removal(kept)], error="55000") == ""
    print("PASS manual deletion requires trusted preceding bindings and an applied retirement, with a rolling 90-day threshold")

    assert gate.scoped(f"""SELECT dashboard_run_admit(1, '{uuid(4)}', 'schema_change', NULL,
        jsonb_build_object('first_change_ns', 1, 'last_change_ns', 1,
            'event_count', 100, 'change', 'known_semantic'))""") == "admitted"
    attempt = gate.checkpoint(uuid(4))
    added = item("Added", "retention")
    repaired = item("Retained", "order_value", "sum")
    renamed = {**repaired, "title": "Amount"}
    desired = snapshot([renamed, added], "Order activity", "Activity")
    renames = [{"op": "rename", "target_kind": kind, "target_id": node, "title": title}
               for kind, node, title in [("page", "pg_Orders", "Order activity"),
                                         ("section", "sec_1_main", "Activity"),
                                         ("item", kept["id"], "Amount")]]
    applied = [change(added, 5), change(repaired, 6, "replace_item"), *renames]
    gate.scoped(gate.publish(attempt, 5, desired, [{**renames[0], "title": "Unapplied"}]), error="22023")
    assert gate.scoped(gate.publish(attempt, 5, desired, applied) + "; "
                       + gate.finish(*attempt, revision="6")) == "6\ncompleted"

    # A raw changelog with lookalike metadata is neither a trusted publisher nor an audited revert.
    spoof = [change(kept, 77), *renames]
    assert gate.scope(f"SELECT dashboard_publish_revision(1, 6, {payload(desired)}, "
                      f"'user', '{OWNER}', 'revert', 'Raw revision', {payload(spoof)}, 0, 6)") == "7"
    assert not gate.inputs()["rename_blocked"]
    assert ("candidate", key(5)) not in signal_set(gate.inputs())
    gate.revert(6, 6, snapshot([kept]), error="55000")
    gate.revert(7, 6, snapshot([kept]), user=VIEWER, error="42501")
    assert db.query("SELECT count(*) FROM audit_log WHERE action = 'dashboard.revert'") == "0"
    assert gate.revert(7, 6, snapshot([kept])) == "8"
    assert db.query("SELECT target_id || ':' || (metadata ->> 'published_revision') "
                    "FROM audit_log WHERE action = 'dashboard.revert'") == "6:8"
    persisted = gate.inputs()
    assert persisted["rename_blocked"]
    assert persisted["renames"] == [{"id": "itm_Retained", "title": "Amount"},
                                     {"id": "pg_Orders", "title": "Order activity"},
                                     {"id": "sec_1_main", "title": "Activity"}]
    assert not gate.inputs(title="Another title")["rename_blocked"]
    assert signal_set(persisted) - signal_set(after_pair) == {("candidate", key(5)), ("candidate", key(6))}
    assert gate.manual(8, snapshot([]), [removal(kept)]) == "9"
    assert ("candidate", key(4)) in signal_set(gate.inputs())
    assert db.query("SELECT count(*) FROM dashboard_archetype_suppressions WHERE archetype = 'retention'") == "0"
    print("PASS audited non-head revert blocks applied additions, replacements and exact renames and restores the prior binding")

    assert gate.inputs(project=2, org=ORG[:-1] + "2") == baseline
    assert gate.inputs(project=1, org=ORG[:-1] + "2") == baseline
    assert gate.scope("SELECT * FROM dashboard_read_negative_signals(1)", project=2, role="bind_worker") == ""
    gate.scope("SELECT * FROM dashboard_read_negative_signals(1)", error="42501")
    gate.scope("SELECT * FROM dashboard_revision_suppression_metadata", role="bind_worker", error="42501")
    gate.scope("SELECT dashboard_capture_reverted_changes(1, 6, 8)", role="bind_worker", error="42501")
    assert gate.inputs()["ranked_keys"] == []
    db.query("UPDATE dashboard_archetype_suppressions SET expires_at = now() - interval '1 second'; "
             f"UPDATE dashboard_suppressions SET expires_at = now() - interval '1 second' WHERE candidate_key = '{key(80)}'")
    assert gate.inputs(80)["ranked_keys"] == [key(80)]
    assert gate.inputs(5)["ranked_keys"] == []
    assert gate.inputs()["rename_blocked"]

    attempt = gate.begin(1, project=2, automatic=True)
    assert gate.scoped(gate.publish(attempt, "NULL", snapshot([a, b]), [change(a, 1), change(b, 13)], project=2)
                       + "; " + gate.finish(*attempt, project=2, revision="1"), project=2) == "1\ncompleted"
    assert gate.manual(1, snapshot([]), [removal(a), removal(b)], project=2) == "2"
    other_org = ORG[:-1] + "2"
    other = gate.inputs(project=2, org=other_org)
    assert signal_set(other) == {("archetype", "throughput"), ("candidate", key(1)), ("candidate", key(13))}
    assert not other["rename_blocked"]
    assert ("candidate", key(13)) not in signal_set(gate.inputs())
    gate.scope(f"""SELECT deletion_append_request(2, '{uuid(90)}', '{{"kind":"project"}}')""",
               project=2, role="bind_worker")
    assert gate.inputs(project=2, org=other_org) == baseline
    db.query("DELETE FROM projects WHERE id = 2")
    for relation in ("dashboard_revision_suppression_metadata", "dashboard_archetype_suppressions",
                     "dashboard_rename_suppressions", "dashboard_suppressions"):
        assert db.query(f"SELECT count(*) FROM {relation} WHERE project_id = 2") == "0"
    print("PASS Mesh consumers honor deadlines and project scope, including project deletion and cascade cleanup")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-negative-signals-") as directory:
        work = Path(directory)
        package = work / "fixture"
        shutil.copytree(HERE / "mesh", package)
        (package / "mesh.toml").write_text(
            '[package]\nname = "bind-dashboard-negative-signals-fixture"\nversion = "0.1.0"\n'
            + '[dependencies]\n'
            + f'bind-dashboard-negative-signals = {{ path = {json.dumps(str(HERE.parent))} }}\n'
            + f'bind-dashboard-patches = {{ path = {json.dumps(str(HERE.parents[1] / "patches"))} }}\n'
        )
        binary = work / "gate"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=180)
        with DATABASE["PinnedPostgres"]() as db:
            DATABASE["bootstrap"](db, through=MIGRATION)
            db.query(f"""
                INSERT INTO users(id) VALUES ('{OWNER}'), ('{VIEWER}');
                INSERT INTO memberships (org_id, user_id, role)
                SELECT id, '{OWNER}'::uuid, 'owner' FROM organizations
                UNION ALL SELECT id, '{VIEWER}'::uuid, 'viewer' FROM organizations
            """)
            print("PostgreSQL", db.query("SHOW server_version"), flush=True)
            verify(Gate(db, binary))
            migrations = ROOT / "db/migrations/postgres"
            command = [*db.psql("bind_migrator", "bind_test"), "-1", "-f"]
            subprocess.run([*command, migrations / f"{MIGRATION}.down.sql"], check=True, timeout=20)
            assert db.query("SELECT count(*) FROM dashboard_suppressions WHERE expires_at = 'infinity'") == "0"
            assert db.query(f"SELECT (expires_at > now() + interval '89 days')::text "
                            f"FROM dashboard_suppressions WHERE candidate_key = '{key(1)}'") == "true"
            subprocess.run([*command, migrations / f"{MIGRATION}.up.sql"], check=True, timeout=20)
            assert signal_set(Gate(db, binary).inputs()) == {("candidate", key(1))}
            print("PASS paired migration restores prior dismissal deadlines and reapplies cleanly")


if __name__ == "__main__":
    main()
