"""Multi-host sequential deploy orchestration per section 15."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path
from typing import Any

from .config import HostConfig, InventoryConfig
from .release import ReleaseBundle, utc_now_iso
from .transport import HostTransport, make_transport

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_ROLLED_BACK = 2
EXIT_ROLLBACK_FAILED = 3
EXIT_LOCK_BUSY = 75


def select_hosts(inventory: InventoryConfig, host_names: list[str] | None) -> list[HostConfig]:
    if not host_names:
        return list(inventory.hosts)
    by_name = {h.name: h for h in inventory.hosts}
    selected: list[HostConfig] = []
    for name in host_names:
        if name not in by_name:
            raise ValueError(f"Unknown host {name!r}; available hosts: {sorted(by_name.keys())}")
        selected.append(by_name[name])
    return selected


def build_node_spec(
    inventory: InventoryConfig,
    host: HostConfig,
    release_id: str | None = None,
    watch_seconds_override: float | None = None,
    watch_interval_override: float | None = None,
    lock_timeout_override: float | None = None,
) -> dict[str, Any]:
    watch = inventory.watch.to_dict()
    if watch_seconds_override is not None:
        watch["seconds"] = watch_seconds_override
    if watch_interval_override is not None:
        watch["interval_seconds"] = watch_interval_override
    return {
        "release_id": release_id,
        "services": host.services,
        "watch": watch,
        "startup_timeout_seconds": inventory.startup_timeout_seconds,
        "readiness_poll_interval_seconds": inventory.readiness_poll_interval_seconds,
        "readiness_consecutive_successes": inventory.readiness_consecutive_successes,
        "http_timeout_seconds": inventory.http_timeout_seconds,
        "drain_timeout_seconds": inventory.drain_timeout_seconds,
        "keep_releases": inventory.keep_releases,
        "lock_timeout_seconds": (
            lock_timeout_override if lock_timeout_override is not None else inventory.lock_timeout_seconds
        ),
    }


def _compute_apply_timeout(spec: dict[str, Any]) -> float:
    n_svcs = max(1, len(spec.get("services") or []))
    startup = float(spec.get("startup_timeout_seconds", 30.0))
    drain = float(spec.get("drain_timeout_seconds", 30.0))
    watch = float((spec.get("watch") or {}).get("seconds", 300.0))
    lock_t = float(spec.get("lock_timeout_seconds", 300.0))
    # Generous outer bound: lock + forward switch + watch + full rollback + buffer
    return lock_t + watch + 2.0 * n_svcs * (startup + drain + 15.0) + 60.0


def upload_release_to_hosts(
    inventory: InventoryConfig,
    bundle: ReleaseBundle,
    hosts: list[HostConfig],
    transports: dict[str, HostTransport],
    lock_timeout_override: float | None = None,
) -> tuple[int, dict[str, Any]]:
    lock_timeout = lock_timeout_override if lock_timeout_override is not None else inventory.lock_timeout_seconds
    expected_hashes = {name: meta["sha256"] for name, meta in bundle.manifest["artifacts"].items()}
    host_results: dict[str, Any] = {}
    worst_rc = EXIT_OK

    for host in hosts:
        rc, res = transports[host.name].upload_and_install(
            release_id=bundle.release_id,
            tarball_path=bundle.tarball_path,
            lock_timeout_seconds=lock_timeout,
        )
        if rc == EXIT_OK:
            remote_hashes = res.get("artifacts")
            if remote_hashes != expected_hashes:
                rc = EXIT_ERROR
                res = {
                    "ok": False,
                    "error": f"Remote verified hashes {remote_hashes} != expected {expected_hashes}",
                    "remote_response": res,
                }
        host_results[host.name] = {"exit_code": rc, "result": res}
        if rc != EXIT_OK:
            worst_rc = rc if worst_rc == EXIT_OK else worst_rc
            break

    return worst_rc, {
        "ok": worst_rc == EXIT_OK,
        "release_id": bundle.release_id,
        "hosts": host_results,
    }


def run_migrations(
    inventory: InventoryConfig,
    bundle: ReleaseBundle,
    hosts: list[HostConfig],
    transports: dict[str, HostTransport],
    repo_root: Path,
    skip_migrations: bool = False,
) -> tuple[bool, dict[str, Any]]:
    mig = inventory.migrations
    if skip_migrations or mig.mode == "none" or not mig.command:
        return True, {"skipped": True, "mode": mig.mode}

    if isinstance(mig.command, str):
        formatted_cmd: list[str] | str = mig.command.format(release_id=bundle.release_id)
    else:
        formatted_cmd = [part.format(release_id=bundle.release_id) for part in mig.command]

    if mig.mode == "local":
        env = os.environ.copy()
        env["BIND_RELEASE_ID"] = bundle.release_id
        env["BIND_ENVIRONMENT"] = inventory.environment
        if isinstance(formatted_cmd, str):
            proc = subprocess.run(
                formatted_cmd,
                shell=True,
                cwd=str(repo_root),
                env=env,
                capture_output=True,
                text=True,
                timeout=mig.timeout_seconds,
                check=False,
            )
        else:
            proc = subprocess.run(
                formatted_cmd,
                cwd=str(repo_root),
                env=env,
                capture_output=True,
                text=True,
                timeout=mig.timeout_seconds,
                check=False,
            )
        ok = proc.returncode == 0
        return ok, {
            "skipped": False,
            "mode": "local",
            "ok": ok,
            "exit_code": proc.returncode,
            "stdout": proc.stdout,
            "stderr": proc.stderr,
        }

    # mig.mode == "host"
    mig_host_name = mig.host or hosts[0].name
    if mig_host_name not in transports:
        mig_host = next(h for h in inventory.hosts if h.name == mig_host_name)
        transports[mig_host_name] = make_transport(mig_host)
    proc = transports[mig_host_name].run_shell_command(formatted_cmd, timeout_seconds=mig.timeout_seconds)
    ok = proc.returncode == 0
    return ok, {
        "skipped": False,
        "mode": "host",
        "host": mig_host_name,
        "ok": ok,
        "exit_code": proc.returncode,
        "stdout": proc.stdout,
        "stderr": proc.stderr,
    }


def deploy_release(
    inventory: InventoryConfig,
    bundle: ReleaseBundle,
    repo_root: Path,
    host_names: list[str] | None = None,
    skip_migrations: bool = False,
    watch_seconds_override: float | None = None,
    watch_interval_override: float | None = None,
    lock_timeout_override: float | None = None,
    rollback_prior_hosts_on_failure: bool = False,
) -> tuple[int, dict[str, Any]]:
    """Run upload -> verify -> migrate -> canary-first host rollout with auto-rollback."""
    hosts = select_hosts(inventory, host_names)
    transports = {h.name: make_transport(h) for h in hosts}

    report: dict[str, Any] = {
        "ok": False,
        "action": "deploy",
        "environment": inventory.environment,
        "release_id": bundle.release_id,
        "git_sha": bundle.manifest.get("git_sha"),
        "mesh_commit": bundle.manifest.get("mesh_commit"),
        "artifacts": bundle.manifest.get("artifacts"),
        "started_at": utc_now_iso(),
        "upload": None,
        "migrations": None,
        "hosts": {},
    }

    # Step 1: Upload and verify SHA-256 on all target hosts before mutating DB or units
    upload_rc, upload_report = upload_release_to_hosts(
        inventory=inventory,
        bundle=bundle,
        hosts=hosts,
        transports=transports,
        lock_timeout_override=lock_timeout_override,
    )
    report["upload"] = upload_report
    if upload_rc != EXIT_OK:
        report["error"] = "Upload/verification failed; aborted before migrations or unit switch"
        report["finished_at"] = utc_now_iso()
        return upload_rc, report

    # Step 2: Run forward-compatible database migrations once (§15 step 2)
    mig_ok, mig_report = run_migrations(
        inventory=inventory,
        bundle=bundle,
        hosts=hosts,
        transports=transports,
        repo_root=repo_root,
        skip_migrations=skip_migrations,
    )
    report["migrations"] = mig_report
    if not mig_ok:
        report["error"] = "Database migrations failed; aborted before switching any host"
        report["finished_at"] = utc_now_iso()
        return EXIT_ERROR, report

    # Step 3..6: Sequential rollout, canary host first (§15 step 6)
    succeeded_hosts: list[HostConfig] = []
    final_rc = EXIT_OK

    for idx, host in enumerate(hosts):
        spec = build_node_spec(
            inventory=inventory,
            host=host,
            release_id=bundle.release_id,
            watch_seconds_override=watch_seconds_override,
            watch_interval_override=watch_interval_override,
            lock_timeout_override=lock_timeout_override,
        )
        timeout = _compute_apply_timeout(spec)
        rc, res = transports[host.name].run_node_command("apply", spec, timeout_seconds=timeout)
        report["hosts"][host.name] = {
            "order": idx + 1,
            "canary": idx == 0,
            "exit_code": rc,
            "result": res,
        }
        if rc != EXIT_OK:
            final_rc = rc
            # Mark remaining hosts untouched (§15: stops the rollout)
            for rem_idx, rem_host in enumerate(hosts[idx + 1 :], start=idx + 2):
                report["hosts"][rem_host.name] = {
                    "order": rem_idx,
                    "canary": False,
                    "skipped": True,
                    "reason": f"Rollout stopped after failure on {host.name}",
                }
            if rollback_prior_hosts_on_failure and succeeded_hosts:
                prior_rb: dict[str, Any] = {}
                for prev_host in reversed(succeeded_hosts):
                    rb_spec = build_node_spec(
                        inventory=inventory,
                        host=prev_host,
                        release_id=None,  # previous_release
                        watch_seconds_override=0.0,
                        lock_timeout_override=lock_timeout_override,
                    )
                    rb_rc, rb_res = transports[prev_host.name].run_node_command(
                        "rollback", rb_spec, timeout_seconds=_compute_apply_timeout(rb_spec)
                    )
                    prior_rb[prev_host.name] = {"exit_code": rb_rc, "result": rb_res}
                    if rb_rc != EXIT_OK:
                        final_rc = EXIT_ROLLBACK_FAILED
                report["prior_hosts_rollback"] = prior_rb
            report["error"] = f"Rollout failed on host {host.name} (exit_code={rc})"
            break
        succeeded_hosts.append(host)

    report["ok"] = final_rc == EXIT_OK
    report["finished_at"] = utc_now_iso()
    return final_rc, report


def rollback_hosts(
    inventory: InventoryConfig,
    target_release: str | None = None,
    host_names: list[str] | None = None,
    watch_seconds_override: float | None = 0.0,
    watch_interval_override: float | None = None,
    lock_timeout_override: float | None = None,
) -> tuple[int, dict[str, Any]]:
    """Roll back selected hosts (in reverse order by default) without running down migrations."""
    hosts = select_hosts(inventory, host_names)
    if not host_names:
        hosts = list(reversed(hosts))
    transports = {h.name: make_transport(h) for h in hosts}

    report: dict[str, Any] = {
        "ok": True,
        "action": "rollback",
        "environment": inventory.environment,
        "target_release": target_release or "<previous_release>",
        "started_at": utc_now_iso(),
        "hosts": {},
    }
    worst_rc = EXIT_OK

    for host in hosts:
        spec = build_node_spec(
            inventory=inventory,
            host=host,
            release_id=target_release,
            watch_seconds_override=watch_seconds_override,
            watch_interval_override=watch_interval_override,
            lock_timeout_override=lock_timeout_override,
        )
        rc, res = transports[host.name].run_node_command(
            "rollback", spec, timeout_seconds=_compute_apply_timeout(spec)
        )
        report["hosts"][host.name] = {"exit_code": rc, "result": res}
        if rc != EXIT_OK:
            report["ok"] = False
            if worst_rc == EXIT_OK or rc == EXIT_ROLLBACK_FAILED:
                worst_rc = rc

    report["finished_at"] = utc_now_iso()
    return worst_rc, report


def inspect_hosts(
    inventory: InventoryConfig,
    verify_mode: bool = False,
    host_names: list[str] | None = None,
) -> tuple[int, dict[str, Any]]:
    hosts = select_hosts(inventory, host_names)
    transports = {h.name: make_transport(h) for h in hosts}
    cmd = "verify" if verify_mode else "status"

    report: dict[str, Any] = {
        "ok": True,
        "action": cmd,
        "environment": inventory.environment,
        "timestamp": utc_now_iso(),
        "hosts": {},
    }
    overall_rc = EXIT_OK
    for host in hosts:
        spec = build_node_spec(inventory=inventory, host=host)
        rc, res = transports[host.name].run_node_command(cmd, spec, timeout_seconds=60.0)
        report["hosts"][host.name] = {"exit_code": rc, "result": res}
        if rc != EXIT_OK:
            report["ok"] = False
            overall_rc = EXIT_ERROR

    return overall_rc, report
