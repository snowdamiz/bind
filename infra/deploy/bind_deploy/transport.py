"""Fixed pre-provisioned node helper over SSH; local mode is test-only."""
from __future__ import annotations

import contextlib
import json
import select
import shlex
import subprocess
import sys
from pathlib import Path

NODE_APPLY = Path(__file__).resolve().parent.parent / "bind-node-apply"


class HostTransport:
    def __init__(self, host):
        self.host = host

    def command(self, args):
        if self.host.synthetic:
            return [sys.executable, "-B", str(NODE_APPLY), "--synthetic-test",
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

    def upload(self, bundle, timeout):
        with bundle.tarball_path.open("rb") as stream:
            return self.run(["install", "--release-id", bundle.release_id,
                             "--manifest-sha256", bundle.identity["manifest_sha256"],
                             "--lock-timeout", str(timeout)], stream=stream, timeout=timeout + 600)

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
def cluster_reservation(inventory):
    """Serialize even separate controllers on the fixed api host.

    The pipe is a lock lifetime, not a command channel. No credentials or
    arbitrary remote commands are sent by the controller.
    """
    host = next(h for h in inventory.hosts if h.role == "api")
    transport = make_transport(host)
    proc = subprocess.Popen(transport.command(["hold-rollout", "--lock-timeout",
                                               str(inventory.lock_timeout)]),
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        if not select.select([proc.stdout], [], [], inventory.lock_timeout + 30)[0]:
            raise ReservationLost("Timed out waiting for cluster rollout reservation")
        raw = proc.stdout.readline()
        try:
            data = json.loads(raw)
        except ValueError as exc:
            raise ReservationLost("Invalid cluster reservation response") from exc
        if data.get("code") == "LOCK_BUSY":
            raise ReservationBusy("Cluster rollout reservation busy")
        if data != {"ok": True, "reservation": "held"}:
            raise ReservationLost("Cluster rollout reservation refused")

        def check():
            if proc.poll() is not None:
                raise ReservationLost("Cluster rollout reservation lost; inspect nodes before retry")

        check()
        yield check
        check()
    finally:
        # Close only the pipe to the helper we launched. A reserved helper
        # exits without altering a unit, release or migration.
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
