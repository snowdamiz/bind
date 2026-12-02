#!/usr/bin/env python3
"""Validate and convert reviewed #48 tofu output JSON, entirely offline."""
import argparse
import hashlib
import ipaddress as ip
import json
import os
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROLES = ("gateway", "api")
PEER = {"gateway": "api", "api": "gateway"}
FIELDS = set("service_name server_id vrack_interface_id public_ipv4 private_ipv4 public_interface private_interface wg_interface wireguard_port peer_ipv4 peer_tcp_ports tls_hostname tls_port".split())
PRIVATE = tuple(map(ip.ip_network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
DOCS = tuple(map(ip.ip_network, ("192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24")))


def require(ok, message):
    if not ok:
        raise ValueError(message)


def reference_firewall(host, v4, v6, admin):
    """Render the authoritative sibling template for comparison ONLY."""
    source = (ROOT.parent / "tofu/templates/staging.nft.tftpl").read_text()
    ports = sorted(map(str, host["peer_tcp_ports"]))
    source = re.sub(r"%\{ if length\(peer_tcp_ports\) > 0 \}(.*?)%\{ endif \}",
                    lambda m: m[1] if ports else "", source, flags=re.S)
    vals = {
        "public_interface": host["public_interface"], "private_interface": host["private_interface"],
        "wg_interface": host["wg_interface"], "private_ip": str(ip.ip_interface(host["private_ipv4"]).ip),
        "peer_ip": host["peer_ipv4"], 'join(", ", peer_tcp_ports)': ", ".join(ports),
        'join(", ", cloudflare_ipv4)': ", ".join(v4), 'join(", ", cloudflare_ipv6)': ", ".join(v6),
        'join(", ", admin_ipv4)': ", ".join(admin),
    }
    return re.sub(r"\$\{([^{}]+)\}", lambda m: vals[m[1]], source)


def code_lines(text):
    return [line.rstrip() for line in text.splitlines() if line.strip()]


def validate_firewall(text, host):
    require(isinstance(text, str) and "\x00" not in text and "\r" not in text and text.endswith("\n"),
            "firewall: expected complete newline-terminated text")
    ranges = []
    for name, version, minimum in (("cloudflare_v4", 4, 1), ("cloudflare_v6", 6, 1), ("admin_v4", 4, 24)):
        matches = re.findall(r"set " + name + r" \{[^{}]*?elements = \{ ([^{}]+) \}\s*\}", text, re.S)
        require(len(matches) == 1, f"firewall: missing or ambiguous {name}")
        values = matches[0].split(", ")
        nets = list(map(ip.ip_network, values))
        require(len(set(nets)) == len(nets) and all(n.version == version and n.prefixlen >= minimum for n in nets),
                f"firewall: invalid {name}")
        ranges.append(values)
    require(code_lines(text) == code_lines(reference_firewall(host, *ranges)),
            "firewall: differs from #48 policy or corresponding host inventory")
    return ranges


def prepare(doc, *, fixture=False):
    hosts, rules, urls, r2 = (doc[n]["value"] for n in ("host_inventory", "nftables_by_host", "origin_https_urls", "r2"))
    for value in (hosts, rules, urls):
        require(isinstance(value, dict) and set(value) == set(ROLES), "expected gateway and api")
    require(set(r2) == {"jurisdiction", "s3_endpoint", "buckets"} and r2["jurisdiction"] == "us"
            and re.fullmatch(r"https://[a-f0-9]{32}\.us\.r2\.cloudflarestorage\.com", r2["s3_endpoint"]),
            "r2: US-jurisdiction HTTPS endpoint required")
    buckets = r2["buckets"]
    require(set(buckets) == {"segments", "backups", "exports"}, "r2: bucket roles missing")
    for role, name in buckets.items():
        require(isinstance(name, str) and name.endswith("-" + role)
                and re.fullmatch(r"[a-z0-9][a-z0-9-]{1,43}[a-z0-9]", name.rsplit("-", 1)[0]),
                "r2: invalid bucket name or #48 prefix")
    require(len({n.rsplit("-", 1)[0] for n in buckets.values()}) == 1, "r2: bucket prefix mismatch")
    private, ranges = {}, {}
    for role, h in hosts.items():
        require(set(h) == FIELDS and h["service_name"].strip() and type(h["server_id"]) is int
                and h["server_id"] > 0, "host_inventory: invalid fields or delivered server ID")
        vni = h["vrack_interface_id"]
        require(vni is None or re.fullmatch(r"[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", vni),
                "host_inventory: invalid VNI")
        require(all(isinstance(h[k], str) for k in ("public_ipv4", "private_ipv4", "peer_ipv4")),
                "host_inventory: addresses must be strings")
        pub = ip.IPv4Address(h["public_ipv4"])
        require(any(pub in n for n in DOCS) if fixture else pub.is_global and not pub.is_multicast and not pub.is_reserved, "host_inventory: wrong public address class")
        addr = ip.IPv4Interface(h["private_ipv4"])
        require(addr.network.prefixlen == 24 and any(addr.network.subnet_of(n) for n in PRIVATE)
                and addr.ip == addr.network.network_address + (10 if role == "gateway" else 11),
                "host_inventory: wrong private subnet/prefix/offset")
        private[role] = addr
        ifaces = [h[k] for k in ("public_interface", "private_interface", "wg_interface")]
        require(len(set(ifaces)) == 3 and all(x != "lo" and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}", x)
                                               for x in ifaces), "host_inventory: invalid interfaces")
        require(h["wireguard_port"] == 51820 and h["tls_port"] == 443, "host_inventory: wrong listener ports")
        ports = h["peer_tcp_ports"]
        require(isinstance(ports, list) and all(type(p) is int and 1 <= p <= 65535 and p not in (22, 80, 443)
                                               for p in ports) and len(set(ports)) == len(ports),
                "host_inventory: invalid peer ports")
        name = h["tls_hostname"]
        prefix = "ingest-staging." if role == "gateway" else "api-staging."
        require(name.startswith(prefix) and len(name) <= 253 and name.count(".") >= 2
                and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x) for x in name.split("."))
                and (name.endswith(".invalid") if fixture else not name.endswith(".invalid"))
                and urls[role] == "https://" + name, "origin_https_urls: hostname mismatch")
        ranges[role] = validate_firewall(rules[role], h)
        if fixture:
            for address in (*ranges[role][0], *ranges[role][2]):
                require(any(ip.IPv4Network(address).subnet_of(n) for n in DOCS), "fixture: non-documentation IPv4 range")
            require(all(ip.IPv6Network(address).subnet_of(ip.IPv6Network("2001:db8::/32")) for address in ranges[role][1]),
                    "fixture: non-documentation IPv6 range")
    require(private["gateway"].network == private["api"].network, "host_inventory: subnet mismatch")
    for role in ROLES:
        require(hosts[role]["peer_ipv4"] == str(private[PEER[role]].ip), "host_inventory: wrong peer address")
    for field in ("service_name", "server_id", "public_ipv4"):
        require(hosts["gateway"][field] != hosts["api"][field], f"host_inventory: duplicate {field}")
    require(hosts["gateway"]["service_name"].lower() != hosts["api"]["service_name"].lower(),
            "host_inventory: duplicate service name (case insensitive)")
    require(hosts["gateway"]["tls_hostname"].split(".", 1)[1] == hosts["api"]["tls_hostname"].split(".", 1)[1],
            "host_inventory: origin zone mismatch")
    require(ranges["gateway"] == ranges["api"], "firewall: cross-host ranges mismatch")
    api_ip = str(private["api"].ip)
    common = {
        "bind_fixture_inventory": fixture, "bind_host_config_approved": False,
        "bind_env": "staging", "ansible_user": "ubuntu", "bind_vrack_cidr": str(private["api"].network),
        "bind_config_dir": "/etc/bind", "bind_credstore_dir": "/etc/credstore.encrypted",
        "bind_releases_dir": "/opt/bind/releases", "bind_current_release_link": "/opt/bind/current",
        "disk_encryption_mount_point": "/srv/bind", "disk_encryption_mapper_name": "bind-data",
        "disk_encryption_tang_port": 7500, "disk_encryption_fs_type": "ext4",
        "disk_encryption_tang_peer_url": "http://{{ vrack_peer_ip }}:7500",
        "tls_dir": "/etc/bind/tls", "tls_ca_cert": "/etc/bind/tls/internal-ca.crt",
        "tls_postgres_cert": "/etc/bind/tls/postgres.crt", "tls_postgres_key": "/etc/bind/tls/postgres.key",
        "tls_clickhouse_cert": "/etc/bind/tls/clickhouse.crt", "tls_clickhouse_key": "/etc/bind/tls/clickhouse.key",
        "bind_postgres_port": 5432, "bind_clickhouse_https_port": 8443,
        "bind_clickhouse_tcp_tls_port": 9440, "bind_clickhouse_interserver_https_port": 9010,
        "bind_clickhouse_keeper_tls_port": 9281, "bind_clickhouse_keeper_raft_port": 9234,
        "bind_clickhouse_metrics_port": 9363,
        "bind_ingest_host": hosts["gateway"]["tls_hostname"], "bind_api_host": hosts["api"]["tls_hostname"],
        "bind_services_postgres_host": api_ip, "bind_services_postgres_port": 5432,
        "bind_services_clickhouse_url": f"https://{api_ip}:8443",
        "bind_services_r2_endpoint": r2["s3_endpoint"],
        **{f"bind_services_r2_{k}_bucket": v for k, v in buckets.items()},
        "postgres_pgbackrest_r2_endpoint": r2["s3_endpoint"].removeprefix("https://"),
        "postgres_pgbackrest_r2_bucket": buckets["backups"],
    }
    result = {}
    for role, h in hosts.items():
        result[role] = {
            "bind_host_role": role, "bind_host_service_name": h["service_name"],
            "bind_host_server_id": h["server_id"], "bind_host_vni": h["vrack_interface_id"],
            "public_ip": h["public_ipv4"], "public_interface": h["public_interface"],
            "vrack_address": h["private_ipv4"], "vrack_ip": str(private[role].ip),
            "vrack_interface": h["private_interface"], "vrack_peer_ip": h["peer_ipv4"],
            "wireguard_interface": h["wg_interface"], "wireguard_listen_port": h["wireguard_port"],
            "peer_tcp_ports": sorted(h["peer_tcp_ports"]), "tls_hostname": h["tls_hostname"],
            "tls_port": h["tls_port"], "origin_https_url": urls[role],
            "bind_nftables_rules": rules[role],  # exact bytes, not the reference render
            "bind_nftables_sha256": hashlib.sha256(rules[role].encode()).hexdigest(),
            "ansible_host": "{{ wireguard_ip }}",
        }
        if fixture:
            result[role].update({
                "wireguard_ip": f"10.99.0.{10 if role == 'gateway' else 11}",
                "wireguard_address": f"10.99.0.{10 if role == 'gateway' else 11}/24",
                "wireguard_peers": [{"name": "synthetic-admin", "public_key": "A"*43 + "=",
                                     "allowed_ips": "10.99.0.1/32"}],
                "disk_encryption_data_device": "/dev/disk/by-id/SYNTHETIC",
                "disk_encryption_luks_uuid": "00000000-0000-0000-0000-000000000002",
                "disk_encryption_tang_thumbprint": "A"*43,
                "disk_encryption_tang_peer_url": f"http://{h['peer_ipv4']}:7500",
            })
    return {"all": {"vars": common, "children": {"staging": {"children": {
        "gateway_hosts": {"hosts": {"gateway": result["gateway"]}},
        "api_hosts": {"hosts": {"api": result["api"]}},
        "clickhouse_hosts": {"hosts": {"api": {}}},
        "postgres_hosts": {"hosts": {"api": {}}},
        "tang_hosts": {"hosts": {"gateway": {}, "api": {}}},
    }}}}}


def handoff_gaps(inventory):
    groups = inventory["all"]["children"]["staging"]["children"]
    gaps = []
    for role in ROLES:
        ports = set(groups[role + "_hosts"]["hosts"][role]["peer_tcp_ports"])
        for port in sorted(({7500} | ({5432, 8443} if role == "api" else set())) - ports):
            gaps.append(f"{role}: peer TCP {port} missing from #48 output")
        if 9100 not in ports:
            gaps.append(f"{role}: remote node exporter scrape (TCP 9100) not permitted")
        if role == "api" and 9363 not in ports:
            gaps.append("api: remote ClickHouse metrics scrape (TCP 9363) not permitted")
    return gaps


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("output", type=Path, help="new inventory path (mode 0600, never overwritten)")
    parser.add_argument("--fixture", action="store_true", help="TEST-NET only; never executable against hosts")
    args = parser.parse_args()
    try:
        inventory = prepare(json.loads(args.input.read_text()), fixture=args.fixture)
        with os.fdopen(os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
            json.dump(inventory, f, indent=2)
            f.write("\n")
        for gap in handoff_gaps(inventory):
            print("HANDOFF GAP:", gap)
    except (ValueError, KeyError, TypeError, AttributeError, OSError) as e:
        parser.exit(1, f"Invalid/unwritable handoff ({type(e).__name__}); inspect local input.\n")


if __name__ == "__main__":
    main()
