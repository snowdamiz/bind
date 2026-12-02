#!/usr/bin/env python3
"""Controller-side, stdin-only WireGuard inventory validation; no network I/O."""
import ipaddress as ip
import json
import re
import sys

from prepare_inventory import PRIVATE, require


def validate(data):
    local = ip.IPv4Interface(data["address"])
    other = ip.IPv4Interface(data["other_address"])
    require(local.ip == ip.IPv4Address(data["ip"]) and local.network == other.network and local.ip != other.ip
            and 24 <= local.network.prefixlen <= 30
            and local.ip not in (local.network.network_address, local.network.broadcast_address)
            and other.ip not in (other.network.network_address, other.network.broadcast_address),
            "inconsistent WireGuard addresses")
    require(any(local.network.subnet_of(n) for n in PRIVATE) and not local.network.overlaps(ip.IPv4Network(data["private"])),
            "WireGuard overlaps vRack or is not RFC1918")
    peers = data["peers"]
    require(isinstance(peers, list) and peers, "explicit admin peers required")
    seen_ips, seen_keys = set(), set()
    for peer in peers:
        require(set(peer) <= {"name", "public_key", "allowed_ips", "keepalive"}, "unexpected peer settings")
        require(re.fullmatch(r"[a-zA-Z0-9_.-]{1,64}", peer["name"]), "invalid peer name")
        key = peer["public_key"]
        require(re.fullmatch(r"[A-Za-z0-9+/]{43}=", key) and key not in seen_keys and key != "A"*43+"=",
                "invalid or duplicate peer public key")
        addr = ip.IPv4Network(peer["allowed_ips"])
        require(addr.prefixlen == 32 and addr.subnet_of(local.network)
                and addr.network_address not in {local.ip, other.ip, local.network.network_address, local.network.broadcast_address}
                and addr not in seen_ips, "each admin needs a distinct in-subnet /32")
        keepalive = peer.get("keepalive", 0)
        require(type(keepalive) is int and 0 <= keepalive <= 65535, "invalid keepalive")
        seen_ips.add(addr)
        seen_keys.add(key)


if __name__ == "__main__":
    try:
        validate(json.load(sys.stdin))
    except (ValueError, KeyError, TypeError, AttributeError):
        sys.exit("invalid WireGuard handoff")
