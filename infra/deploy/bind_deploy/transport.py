"""Host transport abstractions (SSH for staging/prod, Local for disposable test environments)."""

from __future__ import annotations

import json
import os
import secrets
import shlex
import subprocess
from abc import ABC, abstractmethod
from pathlib import Path
from typing import Any

from .config import HostConfig

NODE_APPLY_SCRIPT = Path(__file__).resolve().parent.parent / "bind-node-apply"


def _parse_json_stdout(stdout: str, stderr: str, rc: int, context: str) -> dict[str, Any]:
    text = stdout.strip()
    if text:
        try:
            data = json.loads(text)
            if isinstance(data, dict):
                return data
        except json.JSONDecodeError:
            pass
    return {
        "ok": False,
        "error": f"{context} returned non-JSON output (rc={rc})",
        "stdout": stdout,
        "stderr": stderr,
    }


class HostTransport(ABC):
    def __init__(self, host: HostConfig) -> None:
        self.host = host

    @abstractmethod
    def upload_and_install(
        self,
        release_id: str,
        tarball_path: Path,
        lock_timeout_seconds: float,
    ) -> tuple[int, dict[str, Any]]:
        """Transfer release tarball to host, verify SHA-256 on host, and atomically install."""

    @abstractmethod
    def run_node_command(
        self,
        command: str,
        spec: dict[str, Any],
        timeout_seconds: float,
    ) -> tuple[int, dict[str, Any]]:
        """Execute `bind-node-apply <command>` on the host with JSON spec on stdin."""

    @abstractmethod
    def run_shell_command(
        self,
        command: list[str] | str,
        timeout_seconds: float,
    ) -> subprocess.CompletedProcess[str]:
        """Run an arbitrary command (e.g. database migrations) on the host."""


class LocalTransport(HostTransport):
    """Runs bind-node-apply directly on the local machine against host.root_dir."""

    def _base_env(self) -> dict[str, str]:
        env = os.environ.copy()
        env.update(self.host.env)
        return env

    def upload_and_install(
        self,
        release_id: str,
        tarball_path: Path,
        lock_timeout_seconds: float,
    ) -> tuple[int, dict[str, Any]]:
        cmd = [
            "python3",
            str(NODE_APPLY_SCRIPT),
            "--root-dir",
            self.host.root_dir,
            "--systemctl-bin",
            self.host.systemctl_bin,
            "install",
            "--release-id",
            release_id,
            "--tarball",
            "-",
            "--lock-timeout",
            str(lock_timeout_seconds),
        ]
        tar_bytes = tarball_path.read_bytes()
        proc = subprocess.run(
            cmd,
            input=tar_bytes,
            capture_output=True,
            env=self._base_env(),
            timeout=max(60.0, lock_timeout_seconds + 60.0),
            check=False,
        )
        stdout = proc.stdout.decode("utf-8", errors="replace")
        stderr = proc.stderr.decode("utf-8", errors="replace")
        return proc.returncode, _parse_json_stdout(stdout, stderr, proc.returncode, f"local install on {self.host.name}")

    def run_node_command(
        self,
        command: str,
        spec: dict[str, Any],
        timeout_seconds: float,
    ) -> tuple[int, dict[str, Any]]:
        cmd = [
            "python3",
            str(NODE_APPLY_SCRIPT),
            "--root-dir",
            self.host.root_dir,
            "--systemctl-bin",
            self.host.systemctl_bin,
            command,
            "--spec-file",
            "-",
        ]
        proc = subprocess.run(
            cmd,
            input=json.dumps(spec),
            capture_output=True,
            text=True,
            env=self._base_env(),
            timeout=timeout_seconds,
            check=False,
        )
        return proc.returncode, _parse_json_stdout(
            proc.stdout, proc.stderr, proc.returncode, f"local {command} on {self.host.name}"
        )

    def run_shell_command(
        self,
        command: list[str] | str,
        timeout_seconds: float,
    ) -> subprocess.CompletedProcess[str]:
        if isinstance(command, str):
            return subprocess.run(
                command,
                shell=True,
                capture_output=True,
                text=True,
                env=self._base_env(),
                timeout=timeout_seconds,
                check=False,
            )
        return subprocess.run(
            command,
            capture_output=True,
            text=True,
            env=self._base_env(),
            timeout=timeout_seconds,
            check=False,
        )


class SshTransport(HostTransport):
    """Runs bind-node-apply on remote hosts over SSH (streaming tarballs & JSON specs over stdin)."""

    def __init__(self, host: HostConfig) -> None:
        super().__init__(host)
        if host.ssh is None:
            raise ValueError(f"Host {host.name!r} has transport='ssh' but no ssh config")
        self.ssh = host.ssh
        self._helper_synced = False

    def _ssh_base_cmd(self) -> list[str]:
        cmd = [
            self.ssh.ssh_bin,
            "-o",
            "BatchMode=yes",
            "-o",
            f"ConnectTimeout={self.ssh.connect_timeout_seconds}",
            "-p",
            str(self.ssh.port),
        ]
        if self.ssh.identity_file:
            cmd.extend(["-i", self.ssh.identity_file])
        cmd.extend(self.ssh.extra_args)
        target = f"{self.ssh.user}@{self.ssh.host}" if self.ssh.user else self.ssh.host
        cmd.append(target)
        return cmd

    def _remote_helper_path(self) -> str:
        return f"{self.host.root_dir.rstrip('/')}/bin/bind-node-apply"

    def _sudo_prefix(self) -> str:
        return "sudo -n " if self.ssh.use_sudo else ""

    def ensure_node_helper(self) -> None:
        """Atomically install/update bind-node-apply on the remote host."""
        if self._helper_synced:
            return
        bin_dir = f"{self.host.root_dir.rstrip('/')}/bin"
        helper_path = self._remote_helper_path()
        tmp_path = f"{helper_path}.tmp.{os.getpid()}.{secrets.token_hex(4)}"
        sudo = self._sudo_prefix()
        inner = (
            f"cat > {shlex.quote(tmp_path)} && "
            f"chmod 0755 {shlex.quote(tmp_path)} && "
            f"mv -f {shlex.quote(tmp_path)} {shlex.quote(helper_path)}"
        )
        remote_cmd = f"{sudo}mkdir -p {shlex.quote(bin_dir)} && {sudo}sh -c {shlex.quote(inner)}"
        script_bytes = NODE_APPLY_SCRIPT.read_bytes()
        proc = subprocess.run(
            [*self._ssh_base_cmd(), remote_cmd],
            input=script_bytes,
            capture_output=True,
            timeout=60.0,
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"Failed to install bind-node-apply on {self.host.name} (rc={proc.returncode}): "
                f"{proc.stderr.decode('utf-8', errors='replace').strip()}"
            )
        self._helper_synced = True

    def upload_and_install(
        self,
        release_id: str,
        tarball_path: Path,
        lock_timeout_seconds: float,
    ) -> tuple[int, dict[str, Any]]:
        self.ensure_node_helper()
        sudo = self._sudo_prefix()
        remote_args = [
            self.ssh.python_bin,
            self._remote_helper_path(),
            "--root-dir",
            self.host.root_dir,
            "--systemctl-bin",
            self.host.systemctl_bin,
            "install",
            "--release-id",
            release_id,
            "--tarball",
            "-",
            "--lock-timeout",
            str(lock_timeout_seconds),
        ]
        remote_cmd = sudo + " ".join(shlex.quote(a) for a in remote_args)
        tar_bytes = tarball_path.read_bytes()
        proc = subprocess.run(
            [*self._ssh_base_cmd(), remote_cmd],
            input=tar_bytes,
            capture_output=True,
            timeout=max(120.0, lock_timeout_seconds + 120.0),
            check=False,
        )
        stdout = proc.stdout.decode("utf-8", errors="replace")
        stderr = proc.stderr.decode("utf-8", errors="replace")
        return proc.returncode, _parse_json_stdout(stdout, stderr, proc.returncode, f"ssh install on {self.host.name}")

    def run_node_command(
        self,
        command: str,
        spec: dict[str, Any],
        timeout_seconds: float,
    ) -> tuple[int, dict[str, Any]]:
        self.ensure_node_helper()
        sudo = self._sudo_prefix()
        remote_args = [
            self.ssh.python_bin,
            self._remote_helper_path(),
            "--root-dir",
            self.host.root_dir,
            "--systemctl-bin",
            self.host.systemctl_bin,
            command,
            "--spec-file",
            "-",
        ]
        remote_cmd = sudo + " ".join(shlex.quote(a) for a in remote_args)
        proc = subprocess.run(
            [*self._ssh_base_cmd(), remote_cmd],
            input=json.dumps(spec),
            capture_output=True,
            text=True,
            timeout=timeout_seconds,
            check=False,
        )
        return proc.returncode, _parse_json_stdout(
            proc.stdout, proc.stderr, proc.returncode, f"ssh {command} on {self.host.name}"
        )

    def run_shell_command(
        self,
        command: list[str] | str,
        timeout_seconds: float,
    ) -> subprocess.CompletedProcess[str]:
        remote_cmd = command if isinstance(command, str) else " ".join(shlex.quote(a) for a in command)
        return subprocess.run(
            [*self._ssh_base_cmd(), remote_cmd],
            capture_output=True,
            text=True,
            timeout=timeout_seconds,
            check=False,
        )


def make_transport(host: HostConfig) -> HostTransport:
    if host.transport == "local":
        return LocalTransport(host)
    if host.transport == "ssh":
        return SshTransport(host)
    raise ValueError(f"Unsupported transport: {host.transport!r}")
