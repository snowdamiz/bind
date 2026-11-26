"""Inventory and deploy configuration loading and validation."""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

DEFAULT_SERVICES = ("gateway", "loader", "api", "worker")
DEFAULT_TARGET = "x86_64-unknown-linux-gnu"
HOST_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")


@dataclass
class BuildConfig:
    bin_dir: str = ".build/bin"
    out_dir: str = ".build/releases"
    services: list[str] = field(default_factory=lambda: list(DEFAULT_SERVICES))
    target: str = DEFAULT_TARGET
    command: str | None = None


@dataclass
class MigrationConfig:
    mode: str = "none"  # "none" | "local" | "host"
    command: list[str] | str | None = None
    host: str | None = None
    timeout_seconds: float = 300.0


@dataclass
class WatchConfig:
    seconds: float = 300.0  # §15: 5-minute watch window
    interval_seconds: float = 5.0
    max_restarts: int = 0
    max_error_rate: float = 0.05  # §15 paging threshold: 5% 5xx
    min_error_rate_samples: int = 10
    max_p99_latency_seconds: float = 1.0  # §15 SLO: accept latency P99 < 1s
    min_latency_samples: int = 10

    def to_dict(self) -> dict[str, Any]:
        return {
            "seconds": self.seconds,
            "interval_seconds": self.interval_seconds,
            "max_restarts": self.max_restarts,
            "max_error_rate": self.max_error_rate,
            "min_error_rate_samples": self.min_error_rate_samples,
            "max_p99_latency_seconds": self.max_p99_latency_seconds,
            "min_latency_samples": self.min_latency_samples,
        }


@dataclass
class SshConfig:
    host: str
    user: str = "deploy"
    port: int = 22
    identity_file: str | None = None
    ssh_bin: str = "ssh"
    extra_args: list[str] = field(default_factory=list)
    use_sudo: bool = True
    python_bin: str = "python3"
    connect_timeout_seconds: int = 15


@dataclass
class HostConfig:
    name: str
    transport: str  # "ssh" | "local"
    root_dir: str = "/opt/bind"
    systemctl_bin: str = "systemctl"
    services: list[dict[str, Any]] = field(default_factory=list)
    ssh: SshConfig | None = None
    env: dict[str, str] = field(default_factory=dict)


@dataclass
class InventoryConfig:
    environment: str
    hosts: list[HostConfig]
    build: BuildConfig = field(default_factory=BuildConfig)
    migrations: MigrationConfig = field(default_factory=MigrationConfig)
    watch: WatchConfig = field(default_factory=WatchConfig)
    startup_timeout_seconds: float = 30.0
    readiness_poll_interval_seconds: float = 0.25
    readiness_consecutive_successes: int = 2
    http_timeout_seconds: float = 3.0
    drain_timeout_seconds: float = 30.0  # §15: TimeoutStopSec=30
    keep_releases: int = 5
    lock_timeout_seconds: float = 300.0


def _validate_service(svc: dict[str, Any], host_name: str) -> dict[str, Any]:
    if not isinstance(svc, dict):
        raise ValueError(f"Host {host_name!r}: service entry must be an object")
    name = svc.get("name")
    binary = svc.get("binary")
    strategy = svc.get("strategy")
    if not name or not isinstance(name, str):
        raise ValueError(f"Host {host_name!r}: service missing string 'name'")
    if not binary or not isinstance(binary, str):
        raise ValueError(f"Host {host_name!r} service {name!r}: missing string 'binary'")
    if strategy == "dual_slot":
        if not svc.get("unit_template") or "{slot}" not in str(svc["unit_template"]):
            raise ValueError(
                f"Host {host_name!r} service {name!r}: dual_slot requires 'unit_template' containing '{{slot}}'"
            )
        slots = svc.get("slots")
        if not isinstance(slots, dict) or "a" not in slots or "b" not in slots:
            raise ValueError(f"Host {host_name!r} service {name!r}: dual_slot requires slots 'a' and 'b'")
    elif strategy == "stop_start":
        if not svc.get("unit") or not isinstance(svc["unit"], str):
            raise ValueError(f"Host {host_name!r} service {name!r}: stop_start requires 'unit'")
    else:
        raise ValueError(
            f"Host {host_name!r} service {name!r}: unknown strategy {strategy!r} (expected 'dual_slot' or 'stop_start')"
        )
    return dict(svc)


def load_inventory(path: Path) -> InventoryConfig:
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise ValueError(f"Inventory {path} must be a JSON object")

    environment = str(raw.get("environment") or "").strip()
    if not environment:
        raise ValueError(f"Inventory {path} missing 'environment'")

    raw_build = raw.get("build") or {}
    build = BuildConfig(
        bin_dir=str(raw_build.get("bin_dir", ".build/bin")),
        out_dir=str(raw_build.get("out_dir", ".build/releases")),
        services=list(raw_build.get("services", DEFAULT_SERVICES)),
        target=str(raw_build.get("target", DEFAULT_TARGET)),
        command=raw_build.get("command"),
    )

    raw_mig = raw.get("migrations") or {}
    mig_mode = str(raw_mig.get("mode", "none"))
    if mig_mode not in ("none", "local", "host"):
        raise ValueError(f"Invalid migrations.mode {mig_mode!r}; expected 'none', 'local', or 'host'")
    migrations = MigrationConfig(
        mode=mig_mode,
        command=raw_mig.get("command"),
        host=raw_mig.get("host"),
        timeout_seconds=float(raw_mig.get("timeout_seconds", 300.0)),
    )

    raw_watch = raw.get("watch") or {}
    watch = WatchConfig(
        seconds=float(raw_watch.get("seconds", 300.0)),
        interval_seconds=float(raw_watch.get("interval_seconds", 5.0)),
        max_restarts=int(raw_watch.get("max_restarts", 0)),
        max_error_rate=float(raw_watch.get("max_error_rate", 0.05)),
        min_error_rate_samples=int(raw_watch.get("min_error_rate_samples", 10)),
        max_p99_latency_seconds=float(raw_watch.get("max_p99_latency_seconds", 1.0)),
        min_latency_samples=int(raw_watch.get("min_latency_samples", 10)),
    )

    raw_hosts = raw.get("hosts")
    if not isinstance(raw_hosts, list) or not raw_hosts:
        raise ValueError(f"Inventory {path} must define a non-empty 'hosts' list")

    hosts: list[HostConfig] = []
    seen_names: set[str] = set()
    for h in raw_hosts:
        if not isinstance(h, dict):
            raise ValueError("Each host entry must be an object")
        name = str(h.get("name") or "")
        if not HOST_NAME_RE.match(name):
            raise ValueError(f"Invalid host name {name!r}")
        if name in seen_names:
            raise ValueError(f"Duplicate host name {name!r}")
        seen_names.add(name)

        transport = str(h.get("transport") or "ssh")
        if transport not in ("ssh", "local"):
            raise ValueError(f"Host {name!r}: unsupported transport {transport!r}")

        ssh_cfg: SshConfig | None = None
        if transport == "ssh":
            raw_ssh = h.get("ssh")
            if not isinstance(raw_ssh, dict) or not raw_ssh.get("host"):
                raise ValueError(f"Host {name!r}: ssh transport requires 'ssh.host'")
            ssh_cfg = SshConfig(
                host=str(raw_ssh["host"]),
                user=str(raw_ssh.get("user", "deploy")),
                port=int(raw_ssh.get("port", 22)),
                identity_file=raw_ssh.get("identity_file"),
                ssh_bin=str(raw_ssh.get("ssh_bin", "ssh")),
                extra_args=list(raw_ssh.get("extra_args") or []),
                use_sudo=bool(raw_ssh.get("use_sudo", True)),
                python_bin=str(raw_ssh.get("python_bin", "python3")),
                connect_timeout_seconds=int(raw_ssh.get("connect_timeout_seconds", 15)),
            )

        raw_svcs = h.get("services")
        if not isinstance(raw_svcs, list) or not raw_svcs:
            raise ValueError(f"Host {name!r}: must define a non-empty 'services' list")
        services = [_validate_service(s, name) for s in raw_svcs]

        hosts.append(
            HostConfig(
                name=name,
                transport=transport,
                root_dir=str(h.get("root_dir", "/opt/bind")),
                systemctl_bin=str(h.get("systemctl_bin", "systemctl")),
                services=services,
                ssh=ssh_cfg,
                env={str(k): str(v) for k, v in (h.get("env") or {}).items()},
            )
        )

    if migrations.mode == "host" and migrations.host and migrations.host not in seen_names:
        raise ValueError(f"migrations.host {migrations.host!r} not found in inventory hosts")

    return InventoryConfig(
        environment=environment,
        hosts=hosts,
        build=build,
        migrations=migrations,
        watch=watch,
        startup_timeout_seconds=float(raw.get("startup_timeout_seconds", 30.0)),
        readiness_poll_interval_seconds=float(raw.get("readiness_poll_interval_seconds", 0.25)),
        readiness_consecutive_successes=int(raw.get("readiness_consecutive_successes", 2)),
        http_timeout_seconds=float(raw.get("http_timeout_seconds", 3.0)),
        drain_timeout_seconds=float(raw.get("drain_timeout_seconds", 30.0)),
        keep_releases=int(raw.get("keep_releases", 5)),
        lock_timeout_seconds=float(raw.get("lock_timeout_seconds", 300.0)),
    )
