"""Contract rejection and lifecycle controls; no live host or authority I/O."""
from __future__ import annotations

import contextlib
import copy
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

DEPLOY = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(DEPLOY))

from bind_deploy import node, transport
from bind_deploy.authority import (
    Admission, AuthorityUnavailable, AuthorityUncertain, EffectFailed, validate_migration_receipt,
    validate_reservation,
)
from bind_deploy.live_metrics import workload_snapshot, workload_delta, validate_progress

CLUSTER = {"cluster_id": "staging", "cluster_incarnation": "cluster-1",
           "node_incarnations": {"gateway": "gateway-1", "api": "api-1"}}
HOSTS = {
    role: {"host": role, "role": role, "slot": "a",
           "health_bases": {unit: f"http://10.42.0.{10+i}:{19080+j}"
                            for j, unit in enumerate(node.units(role, "a"))}}
    for i, role in enumerate(("gateway", "api"))
}


def identity(name, sha):
    return {"release_id": name, "git_sha": sha * 40, "mesh_commit": "a" * 40,
            "manifest_sha256": sha * 64, "artifacts": {s: sha * 64 for s in node.SERVICES},
            "mode": "candidate", "git_dirty": False}


GATEWAY_OLD = identity("gateway-old", "1")
API_OLD = identity("api-old", "2")
CANDIDATE = identity("candidate", "3")
OLDER = identity("older", "4")
def reservation(operation="deploy"):
    return {"cluster": CLUSTER, "reservation_id": "reservation-1", "fence": 1,
            "plan": {"operation": operation, "hosts": HOSTS, "targets": ["gateway", "api"],
                     "identity": None if operation == "rollback" else CANDIDATE,
                     "rollback_release": None}}


RESERVATION = reservation()
ROLLBACK_RESERVATION = reservation("rollback")
SNAPSHOT = {r: {"generation": i + 1, "current": current, "previous": OLDER,
                "placement": HOSTS[r]}
            for i, (r, current) in enumerate((("gateway", GATEWAY_OLD), ("api", API_OLD)))}
SCHEMA = {"schema_commit": "schema-2", "migration_set_sha256": "b" * 64,
          "ledger_receipt_sha256": "c" * 64}
RECEIPT = {"reservation": RESERVATION, "identity": CANDIDATE, "snapshot": SNAPSHOT,
           **SCHEMA, "compatible": {"candidate": CANDIDATE, "gateway": GATEWAY_OLD,
                                   "api": API_OLD}}


def spec(role, action="apply"):
    common = {**HOSTS[role], "expected_generation": SNAPSHOT[role]["generation"],
              "cluster_snapshot": SNAPSHOT, "reservation": ROLLBACK_RESERVATION if action == "rollback" else RESERVATION,
              "operation": action,
              "watch": {"seconds": 300, "interval_seconds": 5},
              "startup_timeout": 5, "lock_timeout": 0}
    if action in ("apply", "migrate"):
        common["identity"] = CANDIDATE
    if action == "apply":
        common["migration_receipt"] = RECEIPT
    return common


class FixtureAuthority:
    """Small contract double, not an authority implementation or durability evidence."""
    def __init__(self, reservation=RESERVATION):
        self.reservation = reservation
        self.current = True
        self.admitted = None
        self.admission_count = 0
        self.pending_effect = None
        self.settlements = []
        self.reconcile = None
        self.committed_receipt = None
        self.active = copy.deepcopy(SNAPSHOT)
        self.calls = []

    def call(self, action, request):
        self.calls.append((action, copy.deepcopy(request)))
        if action == "admit":
            if not self.current or self.admitted or request["reservation"] != self.reservation:
                raise RuntimeError("No current exclusive reservation")
            self.admission_count += 1
            self.settlements = []
            self.admitted = {"request": request, "admission_id": f"admission-{self.admission_count}", "verified": True}
            return self.admitted
        if not self.current or request["admission"] != self.admitted:
            raise RuntimeError("Admission not current")
        if action == "settle-effect":
            if self.pending_effect is None or request["effect"] != self.pending_effect:
                raise RuntimeError("No exact pending effect")
            observation = request["observation"]
            if observation["kind"] == "returned":
                outcome, result = "succeeded", observation["result"]
            elif self.reconcile is not None:
                outcome, result = self.reconcile(request)
            else:
                raise RuntimeError("No independent terminal effect evidence")
            settlement = {"effect": self.pending_effect, "outcome": outcome, "result": result,
                          "terminal_evidence_sha256": "d" * 64}
            self.settlements.append(settlement)
            self.pending_effect = None
            return {"request": request, "verified": True, "settlement": settlement}
        if self.pending_effect is not None:
            raise RuntimeError("Unsettled effect fences even the current admission")
        if action == "begin-effect":
            if request["sequence"] != len(self.settlements) + 1:
                raise RuntimeError("Effect sequence mismatch")
            self.pending_effect = {"request": request, "effect_id": f"effect-{self.admission_count}-{request['sequence']}",
                                   "verified": True}
            return self.pending_effect
        if action == "activation":
            receipt = request["migration_receipt"]
            if receipt is not None and receipt != self.committed_receipt:
                raise RuntimeError("Migration not committed")
            return {"request": request, "verified": True, "schema": SCHEMA,
                    "active_snapshot": self.active,
                    "compatible": {"candidate": request["target"],
                                   **{r: state["current"] for r, state in self.active.items()}}}
        if action == "settle":
            if (request["effect_count"] != len(self.settlements) or
                    request["last_settlement"] != (self.settlements[-1] if self.settlements else None)):
                raise RuntimeError("Incomplete effect settlement chain")
            receipt = request["result"].get("migration_receipt")
            if receipt:
                self.committed_receipt = receipt
            self.admitted = None
        return {"request": request, "verified": True}

    def new_reservation(self):
        if self.admitted:
            raise RuntimeError("Unsettled work fences successor")
        self.reservation = {**self.reservation, "fence": self.reservation["fence"] + 1,
                            "reservation_id": "reservation-next"}
        self.current = True

    def admit(self, role, action="apply"):
        scope = {k: v for k, v in spec(role, action).items() if k != "reservation"}
        return Admission(self.call, CLUSTER, HOSTS[role], spec(role, action)["reservation"], action, scope)


def hook_success(*args, **kwargs):
    return SimpleNamespace(returncode=0, stdout=json.dumps({**json.loads(kwargs["input"]), "verified": True}))


class AuthorityTests(unittest.TestCase):
    def test_all_live_mutations_refuse_before_local_effects_if_authority_absent(self):
        with tempfile.TemporaryDirectory(prefix="bind-deploy-contract-") as scratch:
            root = Path(scratch)
            for role, action in (("api", "install"), ("api", "migrate"),
                                 ("gateway", "apply"), ("api", "rollback")):
                with self.subTest(action=action):
                    args = SimpleNamespace(command=action, lock_timeout=0, release_id="candidate",
                                           manifest_sha256=CANDIDATE["manifest_sha256"],
                                           reservation=json.dumps(RESERVATION))
                    with (patch.object(node, "cluster_binding", return_value=CLUSTER),
                          patch.object(node, "authority_call", side_effect=AuthorityUnavailable("unavailable")),
                          patch.object(node, "node_deploy_lock") as lock,
                          patch.object(node, "switch") as switch,
                          patch.object(node, "native_gate") as hook,
                          patch.object(sys, "stdin", io.StringIO(json.dumps(spec(role, action)))),
                          contextlib.redirect_stdout(io.StringIO()) as output):
                        self.assertEqual(node.execute(args, root, Mock(), synthetic=False,
                                                      policy=HOSTS[role]), 1)
                        self.assertEqual(json.loads(output.getvalue())["code"], "AUTHORITY_UNAVAILABLE")
                        lock.assert_not_called()
                        switch.assert_not_called()
                        hook.assert_not_called()
                        self.assertEqual(list(root.iterdir()), [])

    def test_live_reservation_renewal_and_refusal_to_retire_unsettled_work(self):
        calls = []
        def call(action, request):
            calls.append((action, request))
            if action == "acquire":
                return {"request": request, "reservation": RESERVATION, "verified": True}
            if action == "release":
                raise AuthorityUncertain("unresolved admission")
            return {"request": request, "verified": True}
        with (patch.object(node, "cluster_binding", return_value=CLUSTER),
              patch.object(node, "authority_call", side_effect=call),
              patch.object(node.select, "select", side_effect=[([], [], []), ([True], [], [])]),
              patch.object(sys, "stdin", SimpleNamespace(buffer=io.BytesIO(b""))),
              contextlib.redirect_stdout(io.StringIO()) as output):
            with self.assertRaises(AuthorityUncertain):
                node.hold_live_reservation(HOSTS["api"], RESERVATION["plan"])
        self.assertEqual(json.loads(output.getvalue())["reservation"], RESERVATION)
        self.assertEqual([action for action, _ in calls], ["acquire", "renew", "release"])
        self.assertEqual(calls[1][1]["reservation"], RESERVATION)
        self.assertEqual(calls[1][1], calls[2][1])

    def test_controller_exception_does_not_mask_uncertain_retirement(self):
        inventory = SimpleNamespace(synthetic=False, lock_timeout=1, hosts=[SimpleNamespace(role="api")])
        proc = Mock()
        proc.stdin = io.BytesIO()
        proc.stdout = io.BytesIO(json.dumps({"ok": True, "reservation": RESERVATION}).encode() + b"\n")
        proc.poll.return_value = None
        proc.wait.return_value = 3
        with (patch.object(transport, "make_transport"),
              patch.object(transport.subprocess, "Popen", return_value=proc),
              patch.object(transport.select, "select", return_value=([True], [], []))):
            with self.assertRaisesRegex(transport.ReservationLost, "retirement uncertain"):
                with transport.cluster_reservation(inventory, RESERVATION["plan"]) as check:
                    self.assertEqual(check.reservation, RESERVATION)
                    raise ValueError("ordinary controller error")
        self.assertTrue(proc.stdin.closed)

    def test_live_effect_boundaries_refuse_missing_admission(self):
        with patch.object(node.subprocess, "run") as external:
            systemd = node.SystemdClient("/unused-systemctl", live=True)
            with self.assertRaises(AuthorityUnavailable):
                systemd.stop("bind-gateway@a.service")
            with self.assertRaises(AuthorityUnavailable):
                systemd.start("bind-gateway@a.service")
            with self.assertRaises(AuthorityUnavailable):
                node.native_gate(HOSTS["gateway"], CANDIDATE, "drain", False)
            with self.assertRaises(AuthorityUnavailable):
                node.marker_switch(CANDIDATE, False)
            external.assert_not_called()

    def test_missing_or_unbound_migration_receipt_refused_at_node_boundary(self):
        for field, value in (("migration_receipt", None), ("identity", OLDER),
                             ("cluster_snapshot", {**SNAPSHOT, "gateway": SNAPSHOT["api"]})):
            with self.subTest(field=field), self.assertRaises(ValueError):
                node.validate_operation_scope("apply", {**spec("gateway"), field: value}, HOSTS["gateway"])
        for key, value in (("reservation", {**RESERVATION, "fence": 2}),
                           ("identity", OLDER), ("compatible", {"candidate": CANDIDATE, "api": API_OLD}),
                           ("snapshot", {**SNAPSHOT, "gateway": {**SNAPSHOT["gateway"], "current": OLDER}})):
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate_migration_receipt({**RECEIPT, key: value}, RESERVATION, CANDIDATE, SNAPSHOT)

    def test_inflight_loss_fences_successor_and_stops_actual_switch(self):
        auth = FixtureAuthority()
        auth.committed_receipt = RECEIPT
        admission = auth.admit("gateway")
        state = {"schema": 2, **SNAPSHOT["gateway"]}
        systemd = node.SystemdClient("/unused-systemctl", live=True)
        services = node.units("gateway", "a")
        systemd.running_units = Mock(return_value=set(services))
        def stop(*args, **kwargs):
            auth.current = False
            return SimpleNamespace(returncode=0)
        systemd._run = Mock(side_effect=stop)
        systemd.show = Mock(return_value=SimpleNamespace(main_pid=0, active_state="inactive", exec_main_status=0))
        with tempfile.TemporaryDirectory(prefix="bind-deploy-contract-") as scratch:
            root = Path(scratch)
            eps = {next(iter(services)): {"ready_url": "unused"}}
            with (patch.object(node, "preflight", return_value=(state, CANDIDATE, services, eps)),
                  patch.object(node, "native_gate"),
                  patch.object(node, "http_get", return_value=(503, "", None)),
                  patch.object(node, "activate") as activate):
                with self.assertRaises(AuthorityUncertain):
                    node.switch(root, systemd, spec("gateway"), False, "apply", admission)
                activate.assert_not_called()
                self.assertEqual(systemd._run.call_count, 1)
                pending = json.loads((root / "state" / "state.json").read_text())["pending"]
                self.assertEqual(pending["admission"], admission.record)
                self.assertEqual(pending["target"], CANDIDATE)
        with self.assertRaisesRegex(RuntimeError, "fences successor"):
            auth.new_reservation()
        with self.assertRaises(AuthorityUncertain):
            admission.finish("verified", {})
        # Even if a local process could be restarted, the authority still
        # refuses an overlapping admission and a changed incarnation.
        with self.assertRaises(AuthorityUncertain):
            auth.admit("api", "apply")
        other_cluster = {**CLUSTER, "node_incarnations": {**CLUSTER["node_incarnations"], "api": "api-2"}}
        with self.assertRaises(ValueError):
            validate_reservation(RESERVATION, other_cluster)

    def test_native_uncertain_reply_fences_recovery_inside_same_switch(self):
        replies = [subprocess.TimeoutExpired("fixture-hook", 1),
                   SimpleNamespace(returncode=1, stdout=""),
                   SimpleNamespace(returncode=0, stdout="not json"),
                   SimpleNamespace(returncode=0, stdout='{"verified":true}'),
                   SimpleNamespace(returncode=0, stdout='{"verified":false}')]
        for reply in replies:
            with self.subTest(reply=reply), tempfile.TemporaryDirectory() as scratch:
                auth = FixtureAuthority()
                auth.committed_receipt = RECEIPT
                admission = auth.admit("gateway")
                state = {"schema": 2, **SNAPSHOT["gateway"]}
                root = Path(scratch)
                services = node.units("gateway", "a")
                systemd = Mock()
                systemd.running_units.return_value = set(services)
                with (patch.object(node, "preflight", return_value=(state, CANDIDATE, services, {})),
                      patch.object(node, "require_qualification"), patch.object(node, "trusted_file"),
                      patch.object(node.subprocess, "run", side_effect=[reply]) as hook,
                      patch.object(node, "activate") as activate):
                    with self.assertRaises(AuthorityUncertain):
                        node.switch(root, systemd, spec("gateway"), False, "apply", admission)
                    activate.assert_not_called()
                    systemd.stop.assert_not_called()
                    self.assertEqual(hook.call_count, 1)
                    request = json.loads(hook.call_args.kwargs["input"])
                self.assertEqual(request["effect"], auth.pending_effect)
                self.assertEqual(request["admission"], admission.record)
                self.assertEqual(auth.calls[-1][0], "settle-effect")
                self.assertEqual(auth.calls[-1][1]["observation"], {"kind": "unconfirmed"})
                self.assertEqual([req["step"] for act, req in auth.calls if act == "begin-effect"],
                                 ["begin-switch", "drain"])
                pending = json.loads((root / "state" / "state.json").read_text())["pending"]
                self.assertEqual(pending["admission"], admission.record)
                with self.assertRaises(AuthorityUncertain):
                    admission.begin_effect("begin-recovery")
                with self.assertRaises(AuthorityUncertain):
                    admission.finish("rolled_back", {})
                with self.assertRaisesRegex(RuntimeError, "fences successor"):
                    auth.new_reservation()

    def test_confirmed_native_failure_settles_before_compensating_switch_effect(self):
        auth = FixtureAuthority()
        auth.committed_receipt = RECEIPT
        auth.reconcile = lambda request: ("failed", None)
        admission = auth.admit("gateway")
        state = {"schema": 2, **SNAPSHOT["gateway"]}
        services = node.units("gateway", "a")
        eps = {next(iter(services)): {"ready_url": "unused"}}
        systemd = node.SystemdClient("/unused-systemctl", live=True)
        systemd.running_units = Mock(side_effect=[set(services), set(services), set()])
        systemd._run = Mock(return_value=SimpleNamespace(returncode=0))
        systemd.show = Mock(return_value=SimpleNamespace(main_pid=0, active_state="inactive", exec_main_status=0))
        def invoke(*args, **kwargs):
            if not any(s["outcome"] == "failed" for s in auth.settlements):
                raise subprocess.TimeoutExpired("fixture-hook", 1)
            return hook_success(*args, **kwargs)
        with (tempfile.TemporaryDirectory() as scratch,
              patch.object(node, "preflight", return_value=(state, CANDIDATE, services, eps)),
              patch.object(node, "verify_identity"), patch.object(node, "require_qualification"),
              patch.object(node, "trusted_file"), patch.object(node.subprocess, "run", side_effect=invoke),
              patch.object(node, "current_link", return_value=GATEWAY_OLD["release_id"]),
              patch.object(node, "http_get", return_value=(503, "", None)),
              patch.object(node, "activate", return_value={}) as activate, patch.object(node, "watch", return_value=1)):
            code, restored = node.switch(Path(scratch), systemd, spec("gateway"), False, "apply", admission)
            self.assertEqual(code, node.EXIT_ROLLED_BACK)
            self.assertEqual(restored["state"]["current"], GATEWAY_OLD)
            self.assertEqual(activate.call_args.args[5], GATEWAY_OLD)
            admission.finish("rolled_back", restored)
        steps = [(action, req["step"] if action == "begin-effect" else req["effect"]["request"]["step"])
                 for action, req in auth.calls if action in ("begin-effect", "settle-effect")]
        self.assertEqual(steps[:6], [("begin-effect", "begin-switch"), ("settle-effect", "begin-switch"),
                                    ("begin-effect", "drain"), ("settle-effect", "drain"),
                                    ("begin-effect", "begin-recovery"), ("settle-effect", "begin-recovery")])
        self.assertEqual(auth.settlements[1]["outcome"], "failed")
        self.assertEqual(len({s["effect"]["effect_id"] for s in auth.settlements}), len(auth.settlements))
        self.assertIsNone(auth.admitted)

    def test_reconciled_success_can_advance_without_reissuing_native_effect(self):
        auth = FixtureAuthority()
        auth.reconcile = lambda request: ("succeeded", None)
        admission = auth.admit("gateway")
        with (patch.object(node, "require_qualification"), patch.object(node, "trusted_file"),
              patch.object(node.subprocess, "run", side_effect=subprocess.TimeoutExpired("fixture-hook", 1)) as hook):
            node.native_gate(HOSTS["gateway"], CANDIDATE, "drain", False, admission=admission)
            self.assertEqual(hook.call_count, 1)
            admission.check("after-reconciled-drain")
            self.assertIsNone(admission.pending_effect)
        self.assertEqual(auth.settlements[-1]["outcome"], "succeeded")
        self.assertEqual(auth.calls[-2][1]["observation"], {"kind": "unconfirmed"})

    def test_even_verified_hook_reply_requires_exact_terminal_settlement(self):
        for bad in ("unavailable", "other-effect", "nonterminal", "missing-evidence"):
            with self.subTest(bad=bad):
                auth = FixtureAuthority()
                def call(action, request):
                    if action == "settle-effect" and bad == "unavailable":
                        raise AuthorityUncertain("settlement response lost")
                    response = auth.call(action, request)
                    if action == "settle-effect":
                        receipt = copy.deepcopy(response["settlement"])
                        if bad == "other-effect":
                            receipt["effect"]["request"]["admission"]["admission_id"] = "other-admission"
                        elif bad == "nonterminal":
                            receipt["outcome"] = "pending"
                        else:
                            receipt["terminal_evidence_sha256"] = ""
                        response["settlement"] = receipt
                    return response
                scope = {k: v for k, v in spec("gateway").items() if k != "reservation"}
                admission = Admission(call, CLUSTER, HOSTS["gateway"], RESERVATION, "apply", scope)
                with (patch.object(node, "require_qualification"), patch.object(node, "trusted_file"),
                      patch.object(node.subprocess, "run", side_effect=hook_success)):
                    with self.assertRaises(AuthorityUncertain):
                        node.native_gate(HOSTS["gateway"], CANDIDATE, "drain", False, admission=admission)
                with self.assertRaises(AuthorityUncertain):
                    admission.begin_effect("begin-recovery")
                with self.assertRaises(AuthorityUncertain):
                    admission.finish("verified", {})

    def test_systemd_timeout_requires_settlement_before_any_following_effect(self):
        auth = FixtureAuthority()
        admission = auth.admit("gateway")
        systemd = node.SystemdClient("/unused-systemctl", live=True)
        systemd._run = Mock(side_effect=subprocess.TimeoutExpired("fixture-systemd", 1))
        with self.assertRaises(AuthorityUncertain):
            systemd.stop("bind-gateway@a.service", admission=admission, identity=CANDIDATE)
        with self.assertRaises(AuthorityUncertain):
            systemd.start("bind-gateway@a.service", admission=admission, identity=CANDIDATE)
        self.assertEqual(systemd._run.call_count, 1)
        self.assertEqual(auth.pending_effect["request"]["step"], "stop-unit")

    def test_local_journal_failure_does_not_assume_durable_state(self):
        auth = FixtureAuthority()
        admission = auth.admit("gateway")
        with self.assertRaises(AuthorityUncertain):
            with admission.local_effect("commit-switch", state=SNAPSHOT["gateway"]):
                raise OSError("fixture fsync failed")
        self.assertEqual(auth.pending_effect["request"]["step"], "commit-switch")
        with self.assertRaises(AuthorityUncertain):
            admission.begin_effect("begin-recovery")
        with self.assertRaises(AuthorityUncertain):
            admission.finish("verified", {})

    def test_migration_reconciliation_requires_exact_committed_result(self):
        for outcome, receipt in (("succeeded", RECEIPT), ("failed", None),
                                 ("succeeded", {**RECEIPT, "snapshot": {"api": SNAPSHOT["api"]}})):
            with self.subTest(outcome=outcome, valid=receipt == RECEIPT):
                auth = FixtureAuthority()
                auth.reconcile = lambda request: (outcome, receipt)
                admission = auth.admit("api", "migrate")
                with (patch.object(node, "require_qualification"), patch.object(node, "trusted_file"),
                      patch.object(node.subprocess, "run", side_effect=subprocess.TimeoutExpired("fixture-hook", 1))):
                    if receipt == RECEIPT:
                        result = node.migrate_live(spec("api", "migrate"), CANDIDATE, SNAPSHOT["api"], admission)
                        self.assertEqual(result, RECEIPT)
                        self.assertEqual(auth.calls[-1][1]["step"], "migration-committed")
                        admission.finish("verified", {"migration_receipt": result})
                        self.assertEqual(auth.committed_receipt, RECEIPT)
                    else:
                        error = EffectFailed if outcome == "failed" else AuthorityUncertain
                        with self.assertRaises(error):
                            node.migrate_live(spec("api", "migrate"), CANDIDATE, SNAPSHOT["api"], admission)
                        self.assertIsNone(auth.committed_receipt)
                        self.assertNotIn("migration-committed", [req.get("step") for _, req in auth.calls])

    def test_migration_receipt_must_be_committed_and_rechecked_at_activation(self):
        auth = FixtureAuthority()
        unauthorized = auth.admit("gateway")
        with self.assertRaises(AuthorityUncertain):
            unauthorized.activation(CANDIDATE, GATEWAY_OLD, CANDIDATE, SNAPSHOT["gateway"],
                                    RECEIPT, phase="activation")

        auth = FixtureAuthority()
        migrating = auth.admit("api", "migrate")
        with patch.object(node, "native_gate", return_value=RECEIPT) as hook:
            committed = node.migrate_live(spec("api", "migrate"), CANDIDATE, SNAPSHOT["api"], migrating)
        self.assertEqual(hook.call_args.kwargs["migration"]["snapshot"], SNAPSHOT)
        self.assertEqual(hook.call_args.kwargs["previous"], API_OLD)
        self.assertEqual(hook.call_args.kwargs["admission"], migrating)
        migrating.finish("verified", {"migration_receipt": committed})
        first = auth.admit("gateway")
        first.activation(CANDIDATE, GATEWAY_OLD, CANDIDATE, SNAPSHOT["gateway"],
                         RECEIPT, phase="preparation")
        first.activation(CANDIDATE, GATEWAY_OLD, CANDIDATE, SNAPSHOT["gateway"],
                         RECEIPT, phase="activation")
        first.finish("verified", {})
        auth.active["gateway"] = {**SNAPSHOT["gateway"], "generation": 2,
                                  "current": CANDIDATE, "previous": GATEWAY_OLD}
        second = auth.admit("api")
        second.activation(CANDIDATE, API_OLD, CANDIDATE, SNAPSHOT["api"],
                          RECEIPT, phase="preparation")
        auth.committed_receipt = None
        with self.assertRaises(AuthorityUncertain):
            second.activation(CANDIDATE, API_OLD, CANDIDATE, SNAPSHOT["api"],
                              RECEIPT, phase="activation")

    def test_rollback_requires_current_schema_compatibility_and_terminal_settlement(self):
        auth = FixtureAuthority(ROLLBACK_RESERVATION)
        admitted = auth.admit("gateway", "rollback")
        admitted.activation(OLDER, GATEWAY_OLD, OLDER, SNAPSHOT["gateway"], None, phase="activation")
        admitted.finish("verified", {"state": SNAPSHOT["gateway"]})
        auth.new_reservation()
        with self.assertRaises(AuthorityUncertain):
            auth.admit("api", "rollback")

    def test_reservation_scope_refuses_other_release_and_operation(self):
        auth = FixtureAuthority()
        for operation, scope in (
            ("install", {"release_id": "other", "manifest_sha256": CANDIDATE["manifest_sha256"]}),
            ("apply", {**spec("gateway"), "identity": OLDER}),
            ("rollback", spec("gateway", "rollback")),
            ("migrate", spec("gateway", "migrate")),
        ):
            with self.subTest(operation=operation), self.assertRaises(ValueError):
                Admission(auth.call, CLUSTER, HOSTS["gateway"], RESERVATION, operation, scope)
        self.assertEqual(auth.calls, [])

    def test_activation_permit_cannot_omit_other_node_or_change_schema(self):
        for bad in ("schema", "compatible", "active_snapshot"):
            auth = FixtureAuthority()
            auth.committed_receipt = RECEIPT
            def call(action, request):
                result = auth.call(action, request)
                if action == "activation":
                    result[bad] = {}
                return result
            scope = {k: v for k, v in spec("gateway").items() if k != "reservation"}
            admitted = Admission(call, CLUSTER, HOSTS["gateway"], RESERVATION, "apply", scope)
            with self.subTest(bad=bad), self.assertRaises(AuthorityUncertain):
                admitted.activation(CANDIDATE, GATEWAY_OLD, CANDIDATE, SNAPSHOT["gateway"],
                                    RECEIPT, phase="activation")


def metrics(count=100, *, role="gateway", route_filter=None, err=0, slow=0):
    result = []
    for route in sorted(route_filter or ("/v1/batch", "/otlp/v1/logs")):
        def series(name, key, value, n):
            result.append(f'{name}{{service="{role}",route="{route}",{key}="{value}"}} {n}')
        series("bind_http_requests_total", "status", "200", count)
        series("bind_http_requests_total", "status", "500", err)
        series("bind_accept_latency_seconds_bucket", "le", "0.1", count - slow)
        series("bind_accept_latency_seconds_bucket", "le", "1", count - slow)
        series("bind_accept_latency_seconds_bucket", "le", "+Inf", count)
    return "\n".join(result)


class ScopedMetricTests(unittest.TestCase):
    def test_live_gateway_rejects_unscoped_health_generic_or_missing_route(self):
        for data in ('http_requests_total{status="200"} 100',
                     metrics(route_filter=["/healthz", "/v1/config"]),
                     metrics(route_filter=["/v1/batch"]), metrics(role="api"),
                     metrics().replace('route="/v1/batch",', ''),
                     metrics().replace('le="1"', 'le="2"'),
                     metrics() + "\n" + metrics()):
            with self.subTest(data=data[:50]), self.assertRaises(ValueError):
                workload_snapshot(data, "gateway")

    def test_live_watch_uses_scoped_metric_parser(self):
        auth = FixtureAuthority()
        admission = auth.admit("gateway")
        services = node.units("gateway", "a")
        eps = {unit: {"metrics_url": "unused"} for unit in services}
        with patch.object(node, "http_get", return_value=(200, 'http_requests_total{status="200"} 100', None)):
            with self.assertRaisesRegex(ValueError, "Missing scoped"):
                node.watch(Path("/unused"), Mock(), spec("gateway"), services, eps, CANDIDATE,
                           {}, False, admission=admission)

    def test_per_route_watch_rejects_wrong_latency_or_buried_failures(self):
        initial = workload_snapshot(metrics(100), "gateway")
        current = workload_snapshot(metrics(200), "gateway")
        self.assertTrue(workload_delta(initial, current, "gateway", node.compute_histogram_quantile))
        self.assertFalse(workload_delta(initial, initial, "gateway", node.compute_histogram_quantile))
        for data, pattern in ((metrics(200, err=20), "5xx"), (metrics(200, slow=20), "P99")):
            with self.subTest(pattern=pattern), self.assertRaisesRegex(RuntimeError, pattern):
                workload_delta(initial, workload_snapshot(data, "gateway"), "gateway",
                               node.compute_histogram_quantile)
        mixed = metrics(1000, route_filter=["/v1/batch"]) + "\n" + metrics(
            200, route_filter=["/otlp/v1/logs"], err=10)
        with self.assertRaisesRegex(RuntimeError, "5xx"):
            workload_delta(initial, workload_snapshot(mixed, "gateway"), "gateway",
                           node.compute_histogram_quantile)
        with self.assertRaisesRegex(ValueError, "counter reset"):
            validate_progress(current, workload_snapshot(metrics(150), "gateway"))
        with self.assertRaises(ValueError):
            workload_snapshot(metrics().replace('le="+Inf"} 100', 'le="+Inf"} 101'), "gateway")

    def test_adjacent_histogram_must_be_cumulative_even_if_baseline_deltas_pass(self):
        texts = [metrics(100), metrics(200).replace('le="0.1"} 200', 'le="0.1"} 150'),
                 metrics(300).replace('le="0.1"} 300', 'le="0.1"} 290')]
        initial, middle, last = [workload_snapshot(data, "gateway") for data in texts]
        for sample in (middle, last):
            self.assertTrue(workload_delta(initial, sample, "gateway", node.compute_histogram_quantile))
        with self.assertRaisesRegex(ValueError, "adjacent scoped accept latency histogram"):
            validate_progress(middle, last)

        auth = FixtureAuthority()
        admission = auth.admit("gateway")
        services = node.units("gateway", "a")
        eps = {unit: {"metrics_url": binary} for unit, binary in services.items()}
        baseline = {unit: i + 1 for i, unit in enumerate(services)}
        statuses = {unit: SimpleNamespace(main_pid=pid, n_restarts=0) for unit, pid in baseline.items()}
        samples = iter(texts)
        def sample(url, **kwargs):
            return 200, next(samples) if url == "gateway" else "", None
        with (patch.object(node, "http_get", side_effect=sample), patch.object(node, "check_http"),
              patch.object(node, "require_exact", return_value=statuses), patch.object(node, "check_executables"),
              patch.object(node, "current_link", return_value=CANDIDATE["release_id"]),
              patch.object(node.time, "sleep")):
            with self.assertRaisesRegex(ValueError, "adjacent scoped accept latency histogram"):
                node.watch(Path("/unused"), Mock(), spec("gateway"), services, eps, CANDIDATE,
                           baseline, False, admission=admission)


if __name__ == "__main__":
    unittest.main()
