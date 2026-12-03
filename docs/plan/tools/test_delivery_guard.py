import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from delivery_guard import InvalidDecision, check, phase_graph


def unit(**changes):
    return dict(
        acceptance="named task check", stop="pass or record failure and handoff",
        merge_scope="independently reviewable scope", state="planned", kind="ordinary",
        independent_scope=True, source_ready=False, preserved=False, review_exact=False,
        ordinary_qualified=False, base_current=False, pr_open=False, exact_pr_checks=False,
        merge_scope_qualified=False, merge_authorized=False, acceptance_passed=False,
        automated_gitlink_only=False, blocker=None, exception=None, base_unit=None,
        gates=["qualification"], attempts=[],
    ) | changes


def ready(**changes):
    return unit(**(dict(state="active", source_ready=True, review_exact=True,
                        ordinary_qualified=True, base_current=True,
                        candidate="exact reviewed head", base="current intended base") | changes))


def edge(before, after, requires="source_ready"):
    return dict(before=before, after=after, requires=requires, evidence="named interface required by task")


def snapshot(units, kind, name=None, edges=(), **queue):
    action = dict(kind=kind)
    if name is not None:
        action["unit"] = name
    return dict(units=units, dependencies=list(edges), action=action,
                queue=dict(open=0, d19_open=0, ci_available=True, draining_backlog=False) | queue)


def blocker():
    return dict(evidence="stale base and founder live acceptance pending", owner="founder / qualification owner",
                release="exact current-base check receipt and founder acceptance receipt")


class DeliveryGuardTest(unittest.TestCase):
    def rejects(self, decision, message):
        with self.assertRaisesRegex(InvalidDecision, message):
            check(decision)

    def test_409f_b229_deliver_before_growing_detached_stack(self):
        # Representative of independently scoped reviewed work followed by
        # further unmerged descendants, not a claim about current PR state.
        for predecessor in ("409f", "b229"):
            with self.subTest(predecessor=predecessor):
                units = {predecessor: ready(), "next": unit(base_unit=predecessor)}
                edges = [edge(predecessor, "next")]
                self.rejects(snapshot(units, "start", "next", edges), "publishable predecessor")
                check(snapshot(units, "publish", predecessor, edges))
                # PR-event checks have not run yet; publication is not merge.
                units[predecessor] |= dict(pr_open=True, pr="#candidate")
                self.rejects(snapshot(units, "merge", predecessor, edges, open=1), "actual exact PR checks")
                check(snapshot(units, "start", "next", edges, open=1))
                self.rejects(snapshot(units, "start", "next", [], open=1), "stack base")

    def test_39_held_stale_founder_gate_does_not_block_root(self):
        held = ready(state="held", base_current=False, pr_open=True, pr="#39", blocker=blocker())
        units = {"#39": held, "unrelated": unit()}
        check(snapshot(units, "hold", "#39", open=1))
        self.rejects(snapshot(units, "wait", open=1), "unrelated eligible work")
        check(snapshot(units, "start", "unrelated", open=1))
        self.rejects(snapshot(units, "merge", "#39", open=1), "actual exact PR checks")
        units["unrelated"]["base_unit"] = "#39"
        self.rejects(snapshot(units, "start", "unrelated", open=1), "stack base")
        self.rejects(snapshot(units, "start", "unrelated", [edge("#39", "unrelated", "merged")], open=1),
                     "real dependency")
        check(snapshot(units, "start", "unrelated", [edge("#39", "unrelated")], open=1))
        units["#39"]["blocker"]["release"] = ""
        self.rejects(snapshot(units, "hold", "#39", open=1), "missing release")

    def test_ready_root_prioritized_and_hold_stays_local(self):
        units = {"ready": ready(), "other": unit()}
        self.rejects(snapshot(units, "start", "other"), "publish or merge")
        check(snapshot(units, "publish", "ready"))
        self.rejects(snapshot(units, "wait"), "unrelated eligible work")

    def test_publication_requires_exact_pre_pr_evidence(self):
        for flag in ("independent_scope", "source_ready", "review_exact", "ordinary_qualified", "base_current"):
            self.rejects(snapshot({"r": ready(**{flag: False})}, "publish", "r"), "exact source evidence")
        units = {"r": ready()}
        del units["r"]["review_exact"]
        self.rejects(snapshot(units, "publish", "r"), "missing or unknown")
        units["r"]["review_exact"] = None
        self.rejects(snapshot(units, "publish", "r"), "missing or unknown")

    def test_cli_accepts_and_rejects_json(self):
        script = Path(__file__).with_name("delivery_guard.py")
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / "decision.json"
            for kind, expected in (("publish", 0), ("merge", 1)):
                fixture.write_text(json.dumps(snapshot({"r": ready()}, kind, "r")))
                result = subprocess.run([sys.executable, "-B", str(script), str(fixture)],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, expected, result.stderr)
                if expected:
                    self.assertIn("actual exact PR checks", result.stderr)
                else:
                    self.assertIn("not external qualification", result.stdout)

    def test_queue_capacity_and_exception(self):
        units = {"r": ready()}
        for count in (9, 10, 12):
            self.rejects(snapshot(units, "publish", "r", open=count), "queue capacity")
        check(snapshot(units, "publish", "r", open=8))
        check(snapshot(units, "publish", "r", open=9, d19_open=1))
        self.rejects(snapshot(units, "publish", "r", open=10, d19_open=1), "queue capacity")
        self.rejects(snapshot(units, "publish", "r", ci_available=False), "CI")
        for kind in ("governance", "blocker"):
            units["r"]["kind"] = kind
            self.rejects(snapshot(units, "publish", "r", open=10), "queue capacity")
            units["r"]["exception"] = dict(reason="documented exception", evidence="founder request or indispensable queue blocker")
            check(snapshot(units, "publish", "r", open=10))
            units["r"]["exception"] = None

    def test_d19_reserve_single_candidate_and_backlog_exception(self):
        units = {"bump": ready(kind="d19", automated_gitlink_only=True, review_exact=False, ordinary_qualified=False)}
        check(snapshot(units, "publish", "bump", open=9))
        self.rejects(snapshot(units, "publish", "bump", open=9, d19_open=1), "queue capacity")
        self.rejects(snapshot(units, "publish", "bump", open=10, draining_backlog=True), "queue capacity")
        units["bump"]["exception"] = dict(reason="D19 required during inherited backlog drain", evidence="recorded backlog inventory")
        self.rejects(snapshot(units, "publish", "bump", open=10), "queue capacity")
        check(snapshot(units, "publish", "bump", open=10, draining_backlog=True))
        units["bump"] |= dict(pr_open=True, pr="#bump", exact_pr_checks=True, merge_scope_qualified=True, merge_authorized=True)
        self.rejects(snapshot(units, "merge", "bump", open=11, d19_open=1), "actual exact PR checks")
        units["bump"]["ordinary_qualified"] = True
        check(snapshot(units, "merge", "bump", open=11, d19_open=1))

    def test_merge_uses_exact_current_pr_checks_not_task_acceptance(self):
        candidate = ready(pr_open=True, pr="#1", exact_pr_checks=True,
                          merge_scope_qualified=True, merge_authorized=True)
        decision = snapshot({"r": candidate}, "merge", "r", open=1)
        check(decision)  # Later task acceptance can remain pending.
        for flag in ("review_exact", "ordinary_qualified", "base_current", "pr_open",
                     "exact_pr_checks", "merge_scope_qualified", "merge_authorized"):
            modified = copy.deepcopy(decision)
            modified["units"]["r"][flag] = False
            self.rejects(modified, "actual exact PR checks")
        for flag in ("exact_pr_checks", "base_current", "review_exact"):
            modified = copy.deepcopy(decision)
            del modified["units"]["r"][flag]
            self.rejects(modified, "missing or unknown")
            modified["units"]["r"][flag] = "unknown"
            self.rejects(modified, "missing or unknown")
        units = {"parent": ready(), "r": candidate}
        self.rejects(snapshot(units, "merge", "r", [edge("parent", "r")], open=1), "dependency order")
        units["parent"]["state"] = "merged"
        check(snapshot(units, "merge", "r", [edge("parent", "r")], open=1))

    def test_gate_attempts_are_finite_and_evidenced(self):
        previous = dict(gate="qualification", root="head/base A", evidence="failure log 1", outcome="fail")
        decision = snapshot({"r": unit(state="active", attempts=[previous])}, "gate", "r")
        decision["action"] |= dict(gate="qualification", root="head/base A", evidence="failure log 1")
        self.rejects(decision, "identical attempt")
        decision["action"]["root"] = "fixed head/base B"
        check(decision)
        decision["action"] |= dict(gate="new proof stage", root="head/base A")
        self.rejects(decision, "new stage")
        decision["action"] |= dict(finding="failure log 1", evidence="new finding receipt")
        check(decision)
        previous["outcome"] = "infrastructure_failure"
        decision["action"] = dict(kind="gate", unit="r", gate="qualification", root="head/base A",
                                  evidence="runner recovered")
        self.rejects(decision, "targeted retry")
        decision["action"] |= dict(retry="infrastructure", recovery="runner recovered")
        check(decision)
        decision["action"] |= dict(recovery="unrelated")
        self.rejects(decision, "identify recovery")

    def test_infrastructure_retry_cannot_be_evaded_by_changed_root(self):
        previous = dict(gate="qualification", root="head/base A", evidence="runner acquisition failure",
                        outcome="infrastructure_failure")
        decision = snapshot({"r": unit(state="active", attempts=[previous])}, "gate", "r")
        decision["action"] |= dict(gate="qualification", root="head/base B", evidence="source fix")
        self.rejects(decision, "targeted retry")
        decision["action"] |= dict(retry="infrastructure")
        self.rejects(decision, "missing recovery")
        decision["action"] |= dict(evidence=previous["evidence"], recovery=previous["evidence"])
        self.rejects(decision, "new recovery evidence")
        decision["action"] |= dict(evidence="runner recovery receipt", recovery="runner recovery receipt")
        check(decision)
        previous["outcome"] = "fail"
        decision["action"] = dict(kind="gate", unit="r", gate="qualification", root="head/base B",
                                  evidence=previous["evidence"])
        check(decision)  # A genuine corrected source retry is still valid.

    def test_renamed_stage_cannot_reuse_old_dependency_and_evidence(self):
        previous = dict(gate="qualification", root="head/base A", evidence="failure receipt", outcome="fail")
        units = {"r": unit(state="active", attempts=[previous]), "child": unit()}
        dependency = edge("r", "child")
        decision = snapshot(units, "gate", "r", [dependency])
        decision["action"] |= dict(gate="extra proof", root=previous["root"], evidence=previous["evidence"],
                                  dependency="child")
        self.rejects(decision, "new stage")
        decision["action"]["dependency_evidence"] = dependency["evidence"]
        self.rejects(decision, "new stage")
        del decision["action"]["dependency_evidence"]
        decision["action"]["evidence"] = "new required proof receipt"
        self.rejects(decision, "new stage")
        decision["action"]["dependency_evidence"] = dependency["evidence"]
        check(decision)
        units["r"]["attempts"].append(dict(decision["action"], outcome="fail"))
        decision["action"] |= dict(gate="another renamed proof", root="head/base B", evidence="different receipt")
        self.rejects(decision, "new stage")
        units["other_child"] = unit()
        new_dependency = dict(edge("r", "other_child"), evidence="different required interface")
        decision["dependencies"].append(new_dependency)
        decision["action"] |= dict(dependency="other_child", dependency_evidence=new_dependency["evidence"])
        check(decision)

    def test_nonindependent_unit_needs_a_concrete_dependency(self):
        units = {"held": ready(state="held", blocker=blocker()),
                 "descendant": unit(independent_scope=False)}
        self.rejects(snapshot(units, "start", "descendant"), "real dependency")
        check(snapshot(units, "start", "descendant", [edge("held", "descendant")]))
        units["descendant"]["independent_scope"] = True
        check(snapshot(units, "start", "descendant"))

    def test_wait_requires_execution_not_merely_pending_qualification(self):
        units = {"held": ready(state="held", blocker=blocker()),
                 "pending": ready(ordinary_qualified=False)}
        decision = snapshot(units, "wait")
        self.rejects(decision, "pending qualification")
        units["pending"]["running_gate"] = dict(gate="qualification", handle="live job 42",
                                                  candidate=units["pending"]["candidate"], base=units["pending"]["base"])
        check(decision)
        units["pending"]["running_gate"]["candidate"] = "stale head"
        self.rejects(decision, "pending qualification")
        del units["pending"]["running_gate"]["handle"]
        self.rejects(decision, "missing handle")
        units["pending"]["running_gate"] = None
        units["pending"] |= dict(ordinary_qualified=True, pr_open=True, pr="#pending")
        decision["queue"]["open"] = 1
        self.rejects(decision, "pending qualification")
        units["pending"] |= dict(state="held", blocker=blocker())
        check(decision)

    def test_no_more_gates_when_publication_ready(self):
        decision = snapshot({"r": ready()}, "gate", "r")
        decision["action"] |= dict(gate="qualification", root="head/base", evidence="new receipt")
        self.rejects(decision, "deliver ready scope")

    def test_preserve_finished_source_once_when_blocked(self):
        units = {"r": ready(state="held", blocker=blocker())}
        decision = snapshot(units, "preserve", "r")
        decision["action"]["topic"] = "topic/r"
        check(decision)
        units["r"]["preserved"] = True
        self.rejects(decision, "once")

    def test_dependency_cycles_unknown_and_missing_evidence(self):
        units = {"a": unit(), "b": unit()}
        for edges, message in (([edge("a", "a")], "self dependency"),
                               ([edge("a", "b"), edge("b", "a")], "dependency cycle"),
                               ([edge("a", "c")], "unknown dependency endpoint")):
            self.rejects(snapshot(units, "start", "a", edges), message)
        missing = edge("a", "b")
        del missing["evidence"]
        self.rejects(snapshot(units, "start", "b", [missing]), "missing evidence")
        units["a"]["stop"] = ""
        self.rejects(snapshot(units, "start", "a"), "missing stop")

    def test_actual_phase_graph(self):
        roadmap = (Path(__file__).resolve().parents[1] / "18-roadmap.md").read_text()
        nodes, edges = phase_graph(roadmap)
        self.assertEqual((len(nodes), len(edges)), (13, 18))
        with self.assertRaisesRegex(InvalidDecision, "dependency cycle"):
            phase_graph(roadmap.replace("  P11 --> P12\n", "  P11 --> P12\n  P12 --> P0\n"))


if __name__ == "__main__":
    unittest.main()
