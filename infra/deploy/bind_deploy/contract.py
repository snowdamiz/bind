"""Fixed staging placement and release identity shared by controller and node."""
from __future__ import annotations

import ipaddress
import json
import math
import re
from urllib.parse import urlsplit

SERVICES = ("api", "gateway", "loader", "worker")
TARGET = "x86_64-unknown-linux-gnu"
ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"[0-9a-f]{64}")
UNIT = re.compile(r"bind-(?:gateway|api|loader|worker(?:-sandbox)?)(?:@[^ ]+)?\.service")


def release_id(value):
    if not isinstance(value, str) or not ID.fullmatch(value):
        raise ValueError(f"Invalid release id: {value!r}")
    return value


def digest(value, pattern=DIGEST):
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise ValueError(f"Invalid hash: {value!r}")
    return value


def units(role, slot):
    if slot not in ("a", "b"):
        raise ValueError("Origin slot must be a or b")
    if role == "gateway":
        return {f"bind-gateway@{slot}.service": "gateway", "bind-loader@0.service": "loader"}
    if role == "api":
        return {f"bind-api@{slot}.service": "api", "bind-worker.service": "worker",
                "bind-worker-sandbox.service": "worker"}
    raise ValueError("Unknown staging role")


PRIVATE_NETWORKS = tuple(map(ipaddress.IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))


def private_ipv4(ip):
    addr = ipaddress.IPv4Address(ip)
    return any(addr in network for network in PRIVATE_NETWORKS)


def endpoints(role, slot, bases, synthetic):
    if not isinstance(bases, dict) or set(bases) != set(units(role, slot)):
        raise ValueError("Health endpoints must cover exactly the placed units")
    seen = set()
    addresses = set()
    result = {}
    for unit, base in bases.items():
        parsed = urlsplit(base)
        ip = ipaddress.IPv4Address(parsed.hostname or "")
        if (parsed.scheme != "http" or parsed.username or parsed.password or
                parsed.path or parsed.query or parsed.fragment or not parsed.port):
            raise ValueError("Expected direct private HTTP listener URL with explicit port")
        if (synthetic and str(ip) != "127.0.0.1") or (
            not synthetic and not private_ipv4(ip)
        ):
            raise ValueError("Listener outside reviewed staging vRack / synthetic loopback")
        if (ip, parsed.port) in seen:
            raise ValueError("Private health listeners may not share a port")
        seen.add((ip, parsed.port))
        addresses.add(ip)
        result[unit] = {key + "_url": base + "/" + key
                        for key in ("healthz", "readyz", "metrics")}
        result[unit]["health_url"] = result[unit].pop("healthz_url")
        result[unit]["ready_url"] = result[unit].pop("readyz_url")
    if len(addresses) != 1:
        raise ValueError("All health listeners must be on the same host private address")
    return result


def number(value, minimum=0, maximum=86400):
    if (isinstance(value, bool) or not isinstance(value, (int, float)) or
            not math.isfinite(value) or not minimum <= value <= maximum):
        raise ValueError(f"Invalid numeric setting {value!r}")
    return value


def manifest_identity(manifest, manifest_sha):
    if (manifest.get("schema_version") != 2 or manifest.get("target") != TARGET
            or manifest.get("services") != list(SERVICES)
            or type(manifest.get("git_dirty")) is not bool
            or manifest.get("mode") not in ("candidate", "synthetic")):
        raise ValueError("Invalid release manifest contract")
    artifacts = manifest["artifacts"]
    if set(artifacts) != set(SERVICES):
        raise ValueError("Release must contain exactly the four service binaries")
    for meta in artifacts.values():
        digest(meta["sha256"])
        if type(meta["size_bytes"]) is not int or meta["size_bytes"] <= 0:
            raise ValueError("Invalid artifact size")
    return {"release_id": release_id(manifest["release_id"]),
            "git_sha": digest(manifest["git_sha"], SHA),
            "mesh_commit": digest(manifest["mesh_commit"], SHA),
            "manifest_sha256": digest(manifest_sha),
            "artifacts": {k: v["sha256"] for k, v in artifacts.items()},
            "mode": manifest["mode"], "git_dirty": manifest["git_dirty"]}


def json_load(raw):
    def unique(pairs):
        out = {}
        for key, value in pairs:
            if key in out:
                raise ValueError(f"Duplicate JSON key {key!r}")
            out[key] = value
        return out
    return json.loads(raw, object_pairs_hook=unique)
