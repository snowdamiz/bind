"""Sequential, preflighted rollout with generation checks and verified rollback."""
from __future__ import annotations

import contextlib
import fcntl
import os
import subprocess
import time

from .authority import state_binding, validate_migration_receipt
from .release import require_current_source, utc_now_iso
from .transport import make_transport

EXIT_OK, EXIT_ERROR, EXIT_ROLLED_BACK, EXIT_ROLLBACK_FAILED, EXIT_LOCK_BUSY = 0, 1, 2, 3, 75


class LockBusy(RuntimeError):
    pass


@contextlib.contextmanager
def rollout_lock(repo_root, timeout):
    # One controller checkout may not overlap any rollout/migration/rollback.
    # Host locks and generation preconditions cover separate controller copies.
    path = repo_root / ".build" / "deploy-coordinator.lock"
    path.parent.mkdir(exist_ok=True)
    with path.open("a") as lock:
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise LockBusy("Controller rollout lock busy")
                time.sleep(.05)
        yield


def select_hosts(inventory, names=None, reverse=False):
    if names and (len(set(names)) != len(names) or not set(names) <= {h.name for h in inventory.hosts}):
        raise ValueError("Invalid or duplicate host selection")
    hosts = [h for h in inventory.hosts if not names or h.name in names]
    return list(reversed(hosts)) if reverse else hosts


def node_spec(inventory, host, **fields):
    return {"host": host.name, "role": host.role, "slot": host.slot, "health_bases": host.bases,
            "watch": inventory.watch, "startup_timeout": inventory.startup_timeout,
            "lock_timeout": inventory.lock_timeout, **fields}


def upload_release(inventory, bundle, repo_root, check):
    require_current_source(bundle, repo_root, inventory.synthetic)
    report = {"ok": False, "action": "upload", "release_id": bundle.release_id, "hosts": {}}
    for host in inventory.hosts:
        check()
        rc, response = make_transport(host).upload(bundle, inventory.lock_timeout, getattr(check, "reservation", None))
        if rc == 0 and response.get("identity") != bundle.identity:
            rc, response = 1, {"ok": False, "error": "Remote release identity differs from expected"}
        report["hosts"][host.name] = {"exit_code": rc, "result": response}
        if rc:
            return rc, report
    report["ok"] = True
    return 0, report


def prepare(inventory, hosts, action, check, **fields):
    prepared, report = {}, {}
    for host in hosts:
        check()
        transport = make_transport(host)
        spec = node_spec(inventory, host, operation=action, **fields)
        rc, data = transport.node("preflight", spec)
        report[host.name] = {"exit_code": rc, "result": data}
        if rc:
            return rc, prepared, report
        if action == "apply" and data.get("target") != fields["identity"]:
            report[host.name] = {"exit_code": 1, "result": {"ok": False, "error": "Preflight target mismatch"}}
            return 1, prepared, report
        spec["expected_generation"] = data["state"]["generation"]
        if not inventory.synthetic:
            spec["reservation"] = check.reservation
        prepared[host.name] = (transport, spec)
    return 0, prepared, report


def rollout(hosts, prepared, action, report, check):
    for idx, host in enumerate(hosts):
        check()
        transport, spec = prepared[host.name]
        rc, data = transport.node(action, spec)
        report[host.name] = {"exit_code": rc, "result": data, "order": idx + 1,
                             "canary": idx == 0}
        if rc:
            for remaining in hosts[idx + 1:]:
                report[remaining.name] = {"skipped": True, "reason": f"Stopped after {host.name}"}
            return rc
    return 0


def deploy_release(inventory, bundle, repo_root, check):
    report = {"ok": False, "action": "deploy", "release_id": bundle.release_id,
              "identity": bundle.identity, "started_at": utc_now_iso(), "hosts": {}}
    rc, report["upload"] = upload_release(inventory, bundle, repo_root, check)
    if rc:
        return rc, report
    # ALL nodes verify exact bytes, current state, target and prior qualification
    # before any migration or unit mutation. Repeat checks under each node lock.
    rc, prepared, report["preflight"] = prepare(inventory, inventory.hosts, "apply", check, identity=bundle.identity)
    if rc:
        return rc, report
    check()
    if inventory.synthetic:
        if inventory.migrations:
            proc = subprocess.run(inventory.migrations, cwd=repo_root, timeout=300, check=False,
                                  capture_output=True, env={"PATH": os.defpath, "BIND_RELEASE_ID": bundle.release_id})
            rc = proc.returncode
            report["migration"] = {"exit_code": rc}
        else:
            report["migration"] = {"skipped": True}
    else:
        snapshot = {role: state_binding(report["preflight"][role]["result"]["state"])
                    for role in prepared}
        for _, spec in prepared.values():
            spec["cluster_snapshot"] = snapshot
        transport, spec = prepared["api"]
        rc, result = transport.node("migrate", spec)
        report["migration"] = {"exit_code": rc, "result": result}
        if not rc:
            try:
                receipt = validate_migration_receipt(result.get("migration_receipt"), check.reservation,
                                                     bundle.identity, snapshot)
            except ValueError as exc:
                report["migration"]["error"] = str(exc)
                return EXIT_ROLLBACK_FAILED, report
            for _, spec in prepared.values():
                spec["migration_receipt"] = receipt
    if rc:
        return rc if rc in (1, 3, 75) else 1, report
    rc = rollout(inventory.hosts, prepared, "apply", report["hosts"], check)
    report.update(ok=rc == 0, finished_at=utc_now_iso())
    return rc, report


def rollback_hosts(inventory, check, names=None, target=None):
    hosts = select_hosts(inventory, names, reverse=True)
    rc, prepared, preflight = prepare(inventory, hosts, "rollback", check, release_id=target)
    report = {"ok": False, "action": "rollback", "preflight": preflight, "hosts": {}}
    if not rc and not inventory.synthetic:
        snapshot = {role: state_binding(data["result"]["state"]) for role, data in preflight.items()}
        for host in inventory.hosts:
            if host.name not in snapshot:
                check()
                rc, result = make_transport(host).node("status", node_spec(inventory, host))
                if rc or result["state"].get("pending"):
                    return rc or EXIT_ERROR, {**report, "error": "Unselected host state not settled"}
                snapshot[host.name] = state_binding(result["state"])
        for _, spec in prepared.values():
            spec["cluster_snapshot"] = snapshot
    if not rc:
        rc = rollout(hosts, prepared, "rollback", report["hosts"], check)
    report["ok"] = rc == 0
    return rc, report


def inspect_hosts(inventory, action, names=None, check=lambda: None):
    report = {"ok": True, "action": action, "hosts": {}}
    rc = 0
    for host in select_hosts(inventory, names):
        check()
        code, data = make_transport(host).node(action, node_spec(inventory, host))
        report["hosts"][host.name] = {"exit_code": code, "result": data}
        if code:
            rc = code
    report["ok"] = rc == 0
    return rc, report
