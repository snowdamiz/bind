"""Fixed pre-provisioned node helper over SSH; local mode is test-only."""
from __future__ import annotations

import contextlib
import json
import select
import shlex
import subprocess
import sys
from pathlib import Path

from .authority import validate_cluster, validate_reservation

NODE_FIXTURE = Path(__file__).resolve().parent.parent / "tests" / "bind-node-fixture"


class HostTransport:
    def __init__(self, host):
        self.host = host

    def command(self, args):
        if self.host.synthetic:
            return [sys.executable, "-B", str(NODE_FIXTURE),
                    "--root-dir", self.host.root_dir, *args]
        # Never upload/overwrite the privileged helper from the controller.
        # SSH host authentication and placement are pre-provisioned.
        ssh = self.host.ssh
        remote = shlex.join(["sudo", "-n", "/usr/bin/python3", "-B",
                             "/opt/bind/bin/bind-node-apply", *args])
        return ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ConnectTimeout=15", f"{ssh['user']}@{ssh['host']}", remote]

    def run(self, args, *, timeout, payload=None, stream=None, uncertain=False):
        try:
            proc = subprocess.run(self.command(args), input=payload, stdin=stream,
                                  capture_output=True, timeout=timeout, check=False)
            response = json.loads(proc.stdout)
            if (not isinstance(response, dict)
                    or (proc.returncode == 0) != (response.get("ok") is True)
                    or proc.returncode not in (0, 1, 2, 3, 75)):
                raise ValueError("Invalid node receipt")
            return proc.returncode, response
        except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
            # Lost responses after a mutation may mean an interrupted rollout.
            return (3 if uncertain else 1), {"ok": False, "error": f"Node result unknown: {type(exc).__name__}"}

    def upload(self, bundle, timeout, reservation=None):
        with bundle.tarball_path.open("rb") as stream:
            args = ["install", "--release-id", bundle.release_id,
                    "--manifest-sha256", bundle.identity["manifest_sha256"],
                    "--lock-timeout", str(timeout)]
            if not self.host.synthetic:
                args.extend(["--reservation", json.dumps(reservation)])
            return self.run(args, stream=stream, timeout=timeout + 600,
                            uncertain=not self.host.synthetic)

    def node(self, action, spec):
        # Includes native gates (up to 600s each), startup/drain and rollback watch.
        timeout = spec["lock_timeout"] + 2 * spec["watch"]["seconds"] + 6 * spec["startup_timeout"] + 4800
        return self.run([action], payload=json.dumps(spec).encode(), timeout=timeout,
                        uncertain=action in ("apply", "rollback", "migrate"))


def make_transport(host):
    return HostTransport(host)


class ReservationBusy(RuntimeError):
    pass


class ReservationLost(RuntimeError):
    pass


@contextlib.contextmanager
def cluster_reservation(inventory, plan=None):
    """Request durable authority on API; the pipe is only a lifetime signal.
    The synthetic fixture still uses a disposable local lock.
    """
    host = next(h for h in inventory.hosts if h.role == "api")
    transport = make_transport(host)
    args = ["hold-rollout", "--lock-timeout", str(inventory.lock_timeout)]
    if not inventory.synthetic:
        args.extend(["--plan", json.dumps(plan)])
    proc = subprocess.Popen(transport.command(args),
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        if not select.select([proc.stdout], [], [], inventory.lock_timeout + 30)[0]:
            raise ReservationLost("Timed out waiting for cluster rollout reservation")
        raw = proc.stdout.readline()
        try:
            data = json.loads(raw)
        except ValueError as exc:
            raise ReservationLost("Invalid cluster reservation response") from exc
        if not isinstance(data, dict):
            raise ReservationLost("Malformed reservation receipt")
        if data.get("code") == "LOCK_BUSY":
            raise ReservationBusy("Cluster rollout reservation busy")
        if data.get("code") == "AUTHORITY_UNAVAILABLE":
            raise ValueError("Durable cluster authority unavailable")
        reservation = data.get("reservation")
        if data.get("ok") is not True or data != {"ok": True, "reservation": reservation} or (
                reservation != "held" if inventory.synthetic else not isinstance(reservation, dict)):
            raise ReservationLost("Cluster rollout reservation refused")
        if not inventory.synthetic:
            try:
                cluster = validate_cluster(reservation["cluster"], "api")
                validate_reservation(reservation, cluster)
                if reservation["plan"] != plan:
                    raise ValueError("Unexpected reservation plan")
            except (KeyError, TypeError, ValueError) as exc:
                raise ReservationLost("Cluster reservation identity/plan uncertain") from exc

        def check():
            if proc.poll() is not None:
                raise ReservationLost("Cluster rollout reservation lost; inspect nodes before retry")

        check.reservation = None if inventory.synthetic else reservation
        try:
            check()
            yield check
            check()
        finally:
            # Even on an exception inside the controller, retirement must be
            # confirmed. A release refusal cannot be masked by a generic
            # validation or transport error from the rollout body.
            proc.stdin.close()
            try:
                if proc.wait(timeout=65) != 0:
                    raise ReservationLost("Cluster reservation retirement uncertain; reconcile")
            except subprocess.TimeoutExpired as exc:
                raise ReservationLost("Cluster reservation retirement timed out; reconcile") from exc
    finally:
        # A lost/terminated stream may only request retirement. The durable
        # provider must keep unresolved admissions fenced.
        if not proc.stdin.closed:
            proc.stdin.close()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        proc.stdout.close()
