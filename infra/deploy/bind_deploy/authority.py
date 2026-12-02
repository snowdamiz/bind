"""Wire contracts for the independently provisioned durable cluster authority.

The authority, not an SSH connection or a local file lock, owns admissions.
There is deliberately no local implementation or fallback for live hosts.
"""
from __future__ import annotations

from contextlib import contextmanager
from copy import deepcopy

from .contract import digest, SHA, release_id, endpoints

ROLES = {"gateway", "api"}


class AuthorityUnavailable(RuntimeError):
    pass


class AuthorityUncertain(RuntimeError):
    pass


class EffectFailed(RuntimeError):
    """Authority confirmed terminal failure; no late effect can still land."""


def exact(value, fields, label):
    if not isinstance(value, dict) or set(value) != set(fields):
        raise ValueError(f"Invalid {label} fields")
    return value


def identifier(value):
    return release_id(value)


def validate_identity(value):
    exact(value, ("release_id", "git_sha", "mesh_commit", "manifest_sha256",
                  "artifacts", "mode", "git_dirty"), "release identity")
    release_id(value["release_id"])
    digest(value["git_sha"], SHA)
    digest(value["mesh_commit"], SHA)
    digest(value["manifest_sha256"])
    exact(value["artifacts"], ("api", "gateway", "loader", "worker"), "artifact identity")
    for sha in value["artifacts"].values():
        digest(sha)
    if value["mode"] != "candidate" or value["git_dirty"] is not False:
        raise ValueError("Authority requires an exact clean candidate identity")
    return value


def validate_cluster(value, role):
    """Trusted, separately provisioned authority/cluster and host incarnations."""
    exact(value, ("cluster_id", "cluster_incarnation", "node_incarnations"), "cluster binding")
    identifier(value["cluster_id"])
    identifier(value["cluster_incarnation"])
    exact(value["node_incarnations"], ROLES, "node incarnations")
    for incarnation in value["node_incarnations"].values():
        identifier(incarnation)
    if role not in ROLES or len(set(value["node_incarnations"].values())) != 2:
        raise ValueError("Invalid cluster host incarnation")
    return value


def validate_plan(plan):
    exact(plan, ("operation", "hosts", "targets", "identity", "rollback_release"), "rollout plan")
    hosts = exact(plan["hosts"], ROLES, "plan hosts")
    for role, host in hosts.items():
        exact(host, ("host", "role", "slot", "health_bases"), "plan host placement")
        if host["host"] != role or host["role"] != role:
            raise ValueError("Plan host role mismatch")
        endpoints(role, host["slot"], host["health_bases"], False)
    targets = plan["targets"]
    if not isinstance(targets, list) or not targets or len(set(targets)) != len(targets) or not set(targets) <= ROLES:
        raise ValueError("Invalid rollout host order")
    if plan["operation"] in ("upload", "deploy"):
        if set(targets) != ROLES or plan["rollback_release"] is not None:
            raise ValueError("Forward plan must cover both exact roles")
        validate_identity(plan["identity"])
    elif plan["operation"] == "rollback":
        if plan["identity"] is not None:
            raise ValueError("Rollback must select recorded previous release")
        if plan["rollback_release"] is not None:
            release_id(plan["rollback_release"])
    else:
        raise ValueError("Unknown reservation operation")
    return plan


def validate_reservation(value, cluster):
    exact(value, ("cluster", "reservation_id", "fence", "plan"), "reservation")
    if value["cluster"] != cluster:
        raise ValueError("Reservation bound to a different cluster/host incarnation")
    identifier(value["reservation_id"])
    validate_plan(value["plan"])
    if type(value["fence"]) is not int or value["fence"] <= 0:
        raise ValueError("Invalid reservation fence")
    return value


def state_binding(state):
    return {k: state[k] for k in ("generation", "current", "previous", "placement")}


def validate_snapshot(value):
    exact(value, ROLES, "active release snapshot")
    for role, state in value.items():
        exact(state, ("generation", "current", "previous", "placement"), "host state binding")
        if type(state["generation"]) is not int or state["generation"] < 0:
            raise ValueError("Invalid host generation")
        for identity in (state["current"], state["previous"]):
            if identity is not None:
                validate_identity(identity)
        if state["placement"] is None:
            if state["generation"] != 0 or state["current"] is not None or state["previous"] is not None:
                raise ValueError("Missing placement for initialized host")
        else:
            placement = exact(state["placement"], ("host", "role", "slot", "health_bases"), "placement")
            if placement["host"] != role or placement["role"] != role:
                raise ValueError("Incorrect snapshot role")
            if state["generation"] <= 0 or state["current"] is None:
                raise ValueError("Initialized snapshot lacks a committed current release")
            endpoints(role, placement["slot"], placement["health_bases"], False)
    return value


def validate_migration_receipt(receipt, reservation, identity, snapshot):
    exact(receipt, ("reservation", "identity", "snapshot", "schema_commit",
                    "migration_set_sha256", "ledger_receipt_sha256", "compatible"), "migration receipt")
    if (receipt["reservation"] != reservation or receipt["identity"] != identity or
            receipt["snapshot"] != snapshot):
        raise ValueError("Migration receipt is not bound to this reservation, release and active set")
    validate_identity(identity)
    validate_snapshot(snapshot)
    digest(receipt["migration_set_sha256"])
    digest(receipt["ledger_receipt_sha256"])
    identifier(receipt["schema_commit"])
    # Compatibility is for the candidate and exactly the active releases,
    # not the API host's previous binary alone.
    expected = {"candidate": identity, **{r: s["current"] for r, s in snapshot.items()}}
    if receipt["compatible"] != expected:
        raise ValueError("Migration receipt omits or changes an active release compatibility binding")
    return receipt


class Admission:
    """An admitted operation stays durably unresolved until terminal settlement.

    A step check is not the fence. The authority must deny replacement or
    competing admission until even an interrupted, admitted step is settled.
    Network/host/authority loss must never release an in-flight admission.
    """
    def __init__(self, call, cluster, host, reservation, operation, scope):
        self.call = call
        self.request = {"cluster": cluster, "host": host,
                        "reservation": validate_reservation(reservation, cluster),
                        "operation": operation, "scope": scope}
        plan = reservation["plan"]
        role = host["role"]
        allowed = {"upload": {"install"}, "deploy": {"install", "migrate", "apply"},
                   "rollback": {"rollback"}}
        if (operation not in allowed[plan["operation"]] or role not in plan["targets"]
                or host != plan["hosts"][role]):
            raise ValueError("Mutation is outside reserved rollout intent")
        if operation == "install":
            if (scope["release_id"] != plan["identity"]["release_id"] or
                    scope["manifest_sha256"] != plan["identity"]["manifest_sha256"]):
                raise ValueError("Upload differs from reserved release")
        elif operation in ("migrate", "apply"):
            if scope["identity"] != plan["identity"] or (operation == "migrate" and role != "api"):
                raise ValueError("Mutation differs from reserved release/role")
        elif scope.get("release_id") != plan["rollback_release"]:
            raise ValueError("Rollback differs from reserved release assertion")
        if operation in ("migrate", "apply", "rollback"):
            for node_role, state in validate_snapshot(scope["cluster_snapshot"]).items():
                if state["placement"] is not None and state["placement"] != plan["hosts"][node_role]:
                    raise ValueError("Snapshot placement differs from reserved rollout")
        self.effects = False
        self.lost = False
        self.pending_effect = None
        self.effect_count = 0
        self.last_settlement = None
        self.effect_ids = set()
        self.finished = False
        try:
            result = call("admit", self.request)
            exact(result, ("request", "admission_id", "verified"), "admission")
            if result["request"] != self.request or result["verified"] is not True:
                raise ValueError("Admission did not bind the exact request")
            identifier(result["admission_id"])
            self.record = result
        except AuthorityUnavailable:
            raise
        except Exception as exc:
            raise AuthorityUncertain("Admission outcome uncertain; reconcile durable authority") from exc

    def _ready(self):
        if self.lost or self.finished or self.pending_effect is not None:
            raise AuthorityUncertain("Admission lost or effect unsettled; no further mutation permitted")

    def _verified(self, action, details):
        self._ready()
        request = {"admission": self.record, **details}
        try:
            response = self.call(action, request)
            if (not isinstance(response, dict) or response.get("verified") is not True
                    or response != {"request": request, "verified": True}):
                raise ValueError(f"Authority did not verify {action}")
        except Exception as exc:
            self.lost = True
            raise AuthorityUncertain(f"Authority lost during {action}; reconcile before further mutation") from exc

    def check(self, step, **fields):
        self._verified("check", {"step": step, **fields})

    def begin_effect(self, step, **fields):
        self._ready()
        request = {"admission": self.record, "sequence": self.effect_count + 1,
                   "step": step, "details": deepcopy(fields)}
        self.effects = True
        try:
            record = self.call("begin-effect", request)
            exact(record, ("request", "effect_id", "verified"), "effect admission")
            if record["request"] != request or record["verified"] is not True:
                raise ValueError("Effect admission did not bind exact request")
            identifier(record["effect_id"])
            if record["effect_id"] in self.effect_ids:
                raise ValueError("Effect identifier reused")
            self.effect_ids.add(record["effect_id"])
            self.pending_effect = record
            return record
        except Exception as exc:
            self.lost = True
            raise AuthorityUncertain("Effect admission uncertain; reconcile before further mutation") from exc

    def settle_effect(self, record, observation, validate_result):
        """Only the authority can settle an effect, including a lost reply.

        A returned command is merely an observation. The settlement attests
        that the exact admitted effect is terminal, reconciled, and cannot
        land later. It must be committed before another step is admitted.
        """
        if self.lost or self.pending_effect is None or record != self.pending_effect:
            raise AuthorityUncertain("No current exact effect to settle")
        request = {"admission": self.record, "effect": record, "observation": observation}
        try:
            response = self.call("settle-effect", request)
            exact(response, ("request", "verified", "settlement"), "effect settlement response")
            if response["request"] != request or response["verified"] is not True:
                raise ValueError("Effect settlement did not bind exact request")
            settlement = exact(response["settlement"], ("effect", "outcome", "result", "terminal_evidence_sha256"),
                               "terminal effect settlement")
            if settlement["effect"] != record or settlement["outcome"] not in ("succeeded", "failed"):
                raise ValueError("No terminal settlement for exact effect")
            digest(settlement["terminal_evidence_sha256"])
            result = settlement["result"]
            if settlement["outcome"] == "succeeded":
                if observation["kind"] == "returned" and result != observation["result"]:
                    raise ValueError("Terminal result differs from observed result")
                validate_result(result)
            elif result is not None:
                raise ValueError("Failed effect cannot supply a successful result")
        except Exception as exc:
            self.lost = True
            raise AuthorityUncertain("Effect outcome uncertain; reconcile before further mutation") from exc
        self.last_settlement = settlement
        self.effect_count += 1
        self.pending_effect = None
        if settlement["outcome"] == "failed":
            raise EffectFailed(f"Authority confirmed terminal failure of {record['request']['step']}")
        return result

    def run_effect(self, step, perform, validate_result, **fields):
        record = self.begin_effect(step, **fields)
        try:
            result = perform(record)
        except Exception:
            # Timeout, nonzero exit, malformed or missing reply does not say
            # whether an edge, systemd or database effect can still occur.
            observation = {"kind": "unconfirmed"}
        else:
            observation = {"kind": "returned", "result": result}
        return self.settle_effect(record, observation, validate_result)

    @contextmanager
    def local_effect(self, step, **fields):
        record = self.begin_effect(step, **fields)
        try:
            yield
            self.settle_effect(record, {"kind": "returned", "result": None}, require_empty_result)
        except Exception as exc:
            # Local journal/link/staging failures can leave partially written
            # state. Do not try recovery with an unverified local transaction.
            self.lost = True
            raise AuthorityUncertain("Local effect not verified; reconcile state before further mutation") from exc

    def activation(self, identity, old, target, state, receipt, *, phase):
        """Consume authority's exact committed schema/compatibility permit.

        In the forward case this must be the exact migration receipt from
        the admitted operation (not a different release or newer schema).
        Rollback must prove compatibility under the *current* committed
        schema, without running a down migration.
        """
        scope = self.request["scope"]
        operation = self.request["operation"]
        snapshot = scope["cluster_snapshot"]
        role = self.request["host"]["role"]
        expected_target = scope["identity"] if operation == "apply" else snapshot[role]["previous"]
        if (identity not in (old, target) or identity is None or target != expected_target
                or old != state["current"] or state_binding(state) != snapshot[role]
                or phase not in ("preparation", "activation")):
            raise ValueError("Activation identity or state outside admitted switch")
        if operation == "apply":
            validate_migration_receipt(receipt, self.request["reservation"], target, snapshot)
            if receipt != scope["migration_receipt"]:
                raise ValueError("Activation receipt differs from admitted migration")
        elif operation != "rollback" or receipt is not None:
            raise ValueError("Invalid activation operation/receipt")
        self._ready()
        request = {"admission": self.record, "phase": phase, "identity": identity,
                   "old": old, "target": target, "state": state_binding(state),
                   "migration_receipt": receipt}
        try:
            response = self.call("activation", request)
            exact(response, ("request", "verified", "schema", "active_snapshot", "compatible"), "activation permit")
            if response["request"] != request or response["verified"] is not True:
                raise ValueError("Activation permit does not bind the exact request")
            schema = exact(response["schema"], ("schema_commit", "migration_set_sha256",
                                                "ledger_receipt_sha256"), "committed schema")
            identifier(schema["schema_commit"])
            digest(schema["migration_set_sha256"])
            digest(schema["ledger_receipt_sha256"])
            if receipt is not None and schema != {k: receipt[k] for k in schema}:
                raise ValueError("Activation permit is for a different migration commit")
            active = validate_snapshot(response["active_snapshot"])
            # A completed canary can advance the other host, but no unrelated
            # release or generation may appear in this reservation.
            order = self.request["reservation"]["plan"]["targets"]
            prior = set(order[:order.index(role)])
            for other, initial in snapshot.items():
                observed = active[other]
                if other not in prior:
                    if observed != initial:
                        raise ValueError("Unsettled or unexpected active host transition")
                    continue
                advanced_target = scope["identity"] if operation == "apply" else initial["previous"]
                if (not advanced_target or
                        observed["generation"] != initial["generation"] + 1 or
                        observed["current"] != advanced_target or observed["previous"] != initial["current"] or
                        observed["placement"] != self.request["reservation"]["plan"]["hosts"][other]):
                    raise ValueError("Unexpected active release transition since migration/preflight")
            expected = {"candidate": target, **{r: s["current"] for r, s in active.items()}}
            if response["compatible"] != expected:
                raise ValueError("Activation permit lacks exact cluster compatibility")
        except Exception as exc:
            self.lost = True
            raise AuthorityUncertain("Committed schema/compatibility authority unavailable at activation") from exc
        if phase == "activation":
            self.effects = True

    def finish(self, outcome, result):
        self._verified("settle", {"outcome": outcome, "result": result,
                                  "effect_count": self.effect_count, "last_settlement": self.last_settlement})
        self.finished = True


def require_empty_result(result):
    if result is not None:
        raise ValueError("Unexpected successful effect result")
