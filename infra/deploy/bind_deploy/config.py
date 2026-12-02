"""Strict two-role staging inventory; synthetic fixtures are explicit."""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import re
from urllib.parse import urlsplit

from .contract import ID, endpoints, json_load, number, private_ipv4, units

DEFAULT_SERVICES = ("api", "gateway", "loader", "worker")
DEFAULT_TARGET = "x86_64-unknown-linux-gnu"


@dataclass
class HostConfig:
    name: str
    role: str
    slot: str
    bases: dict
    root_dir: str
    synthetic: bool
    ssh: dict | None

    @property
    def systemctl_bin(self):
        return str(Path(self.root_dir) / "fake-systemctl") if self.synthetic else "/usr/bin/systemctl"


@dataclass
class InventoryConfig:
    environment: str
    synthetic: bool
    hosts: list[HostConfig]
    watch: dict
    startup_timeout: float
    lock_timeout: float
    migrations: list[str] | None


def load_inventory(path: Path) -> InventoryConfig:
    raw = json_load(path.read_text())
    synthetic = raw.get("mode") == "synthetic"
    if raw.get("mode") not in ("synthetic", "live"):
        raise ValueError("Inventory mode must be explicitly synthetic or live")
    if raw.get("environment") != ("disposable-test" if synthetic else "staging"):
        raise ValueError("Invalid environment for deployment mode")
    if not synthetic and raw.get("fixture") is not False:
        raise ValueError("Refusing example or unapproved staging inventory")
    hosts = []
    for h in raw["hosts"]:
        name, role, slot = h["name"], h["role"], h.get("slot", "a")
        if not ID.fullmatch(name) or name != role:
            raise ValueError("Staging host names must match the gateway/api role")
        units(role, slot)
        endpoints(role, slot, h["health_bases"], synthetic)
        root = Path(h.get("root_dir", "/opt/bind"))
        ssh = h.get("ssh")
        if synthetic:
            if (h.get("transport") != "local" or ssh is not None or
                    not root.is_absolute() or root.resolve() != root or
                    root.parent.parent != Path("/tmp").resolve() or
                    not root.parent.name.startswith("bind-deploy-test-") or root.name != role or
                    not (root / "fake-systemctl").is_file()):
                raise ValueError("Synthetic mode requires a disposable test root and fake systemctl")
        else:
            if h.get("transport") != "ssh" or root != Path("/opt/bind") or not isinstance(ssh, dict):
                raise ValueError("Live hosts require the fixed deployment root and SSH")
            if not private_ipv4(ssh["host"]) or not re.fullmatch(r"[a-z_][a-z0-9_-]*", ssh["user"]):
                raise ValueError("Live SSH requires a private WireGuard address and valid user")
            if set(ssh) != {"host", "user"}:
                raise ValueError("SSH options are fixed; configure host trust outside this inventory")
        hosts.append(HostConfig(name, role, slot, h["health_bases"], str(root), synthetic, ssh))
    if [h.role for h in hosts] not in (["gateway", "api"], ["api", "gateway"]):
        raise ValueError("Inventory must contain exactly one gateway and one api host, canary first")
    if len({h.root_dir for h in hosts}) != 2 and synthetic:
        raise ValueError("Disposable hosts must have independent roots")
    if not synthetic:
        admin = {h.ssh["host"] for h in hosts}
        private = {urlsplit(next(iter(h.bases.values()))).hostname for h in hosts}
        if len(admin) != 2 or len(private) != 2 or admin & private:
            raise ValueError("Live hosts require distinct WireGuard and vRack addresses")
    watch = raw.get("watch", {})
    seconds = number(watch.get("seconds", 300), 0 if synthetic else 300)
    interval = number(watch.get("interval_seconds", 5), 0.02, 30)
    startup = number(raw.get("startup_timeout_seconds", 30), .5, 600)
    lock = number(raw.get("lock_timeout_seconds", 300), 0, 3600)
    migration = raw.get("migration_command")
    if migration is not None and (not isinstance(migration, list) or not migration or
                                  not all(isinstance(v, str) and v for v in migration)):
        raise ValueError("Migration command must be an argument vector")
    if not synthetic and migration is not None:
        raise ValueError("Live forward-only migrations require the qualified host hook")
    return InventoryConfig(raw["environment"], synthetic, hosts,
                           {"seconds": seconds, "interval_seconds": interval},
                           startup, lock, migration)
