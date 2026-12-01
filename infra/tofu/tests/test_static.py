"""Credential-free source invariants; not a substitute for tofu validate/plan."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]


def read(name):
    return (ROOT / name).read_text(encoding="utf-8")


class StagingStaticChecks(unittest.TestCase):
    def test_provider_pins_and_encryption(self):
        source = read("versions.tf")
        self.assertRegex(source, r'source\s*=\s*"ovh/ovh"\s+version\s*=\s*"2\.26\.0"')
        self.assertRegex(source, r'source\s*=\s*"cloudflare/cloudflare"\s+version\s*=\s*"5\.29\.0"')
        self.assertIn('endpoint = "ovh-us"', source)
        self.assertRegex(source, r"passphrase\s*=\s*var\.state_passphrase")
        self.assertRegex(source, r'encrypted_metadata_alias\s*=\s*"bind_staging_pbkdf2_v1"')
        for attr, value in (
            ("key_length", "32"), ("iterations", "600000"),
            ("salt_length", "32"), ("hash_function", '"sha512"'),
        ):
            self.assertRegex(source, rf"(?m)^\s*{attr}\s*=\s*{re.escape(value)}[ \t]*$")
        for name in ("state", "plan"):
            self.assertRegex(
                source,
                rf"\b{name}\s*\{{\s*method\s*=\s*method\.aes_gcm\.staging\s+enforced\s*=\s*true\s*\}}",
            )
        self.assertNotRegex(source, r"(?m)^\s*(api_token|api_key|application_key|application_secret|consumer_key)\s*=")

    def test_dependency_lock_matches_exact_pins(self):
        lock = read(".terraform.lock.hcl")
        entries = re.findall(
            r'provider "registry\.opentofu\.org/([^"]+)"\s*\{\s*version\s*=\s*"([^"]+)"\s*constraints\s*=\s*"([^"]+)"\s*hashes\s*=\s*\[(.*?)\]',
            lock,
            re.S,
        )
        self.assertCountEqual(
            [(name, version, constraint) for name, version, constraint, _ in entries],
            [("ovh/ovh", "2.26.0", "2.26.0"), ("cloudflare/cloudflare", "5.29.0", "5.29.0")],
        )
        for _, _, _, hashes in entries:
            self.assertRegex(hashes, r'"h1:[A-Za-z0-9+/]{43}="')
            self.assertRegex(hashes, r'"zh:[0-9a-f]{64}"')

    def test_only_intended_resources(self):
        source = "\n".join(path.read_text() for path in ROOT.glob("*.tf"))
        self.assertCountEqual(
            re.findall(r'(?m)^resource\s+"([^"]+)"\s+"([^"]+)"', source),
            [
                ("ovh_vrack", "staging"),
                ("ovh_vrack_dedicated_server", "staging"),
                ("ovh_vrack_dedicated_server_interface", "staging"),
                ("cloudflare_dns_record", "staging"),
                ("cloudflare_r2_bucket", "staging"),
            ],
        )
        self.assertNotRegex(source, r'(?m)^\s*provisioner\s+"')
        self.assertNotRegex(source, r'(?m)^data\s+"(?:external|ovh_order_cart[^"]*)"')
        self.assertEqual(len(re.findall(r"prevent_destroy\s*=\s*true", source)), 5)

    def test_two_servers_one_vrack(self):
        self.assertIn('toset(keys(var.servers)) == toset(["gateway", "api"])', read("variables.tf"))
        source = read("network.tf")
        self.assertIn('data "ovh_dedicated_server" "staging"', source)
        self.assertIn('self.datacenter == var.expected_datacenter', source)
        self.assertIn('count = var.vrack.plan == null ? 0 : 1', source)
        self.assertIn('if server.vrack_interface_id == null', source)
        self.assertIn('if server.vrack_interface_id != null', source)
        self.assertRegex(source, r'server_id\s*=\s*tostring\(data\.ovh_dedicated_server\.staging\[each\.key\]\.server_id\)')
        self.assertIn('interface_id = each.value.vrack_interface_id', source)
        self.assertRegex(source, r'gateway\s*=\s*cidrhost\(var\.vrack_cidr, 10\)')
        self.assertRegex(source, r'api\s*=\s*cidrhost\(var\.vrack_cidr, 11\)')

    def test_network_identity_and_vni_guards_are_blocking(self):
        source = read("network.tf")
        self.assertRegex(source, r'postcondition\s*\{\s*condition\s*=\s*self\.state == "ok"')
        self.assertIn("self.server_id > 0", source)
        for attr in ("ip", "server_id"):
            self.assertIn(
                f"length(distinct([for server in data.ovh_dedicated_server.staging : server.{attr}])) == 2",
                source,
            )
        resources = source.split('\nresource "')[1:]
        self.assertEqual(len(resources), 3)
        for resource in resources:
            self.assertRegex(resource, r"precondition\s*\{\s*condition\s*=\s*local\.distinct_servers")
        vni_resource = resources[-1]
        self.assertIn('ovh_vrack_dedicated_server_interface', vni_resource)
        self.assertIn('if vni.uuid == each.value.vrack_interface_id', vni_resource)
        self.assertIn('vni.vrack == null || vni.vrack == "" || vni.vrack == local.vrack_service_name', vni_resource)
        self.assertRegex(vni_resource, r"precondition\s*\{\s*condition\s*=\s*length\(\[")
        self.assertIn("]) == 1", vni_resource)

    def test_dns_publication_is_opt_in_and_strict(self):
        self.assertRegex(read("variables.tf"), r'variable "publish_dns"\s*\{[^}]*default\s*=\s*false')
        source = read("dns.tf")
        self.assertIn('for_each = var.publish_dns ? local.dns_names : {}', source)
        self.assertIn('content = data.ovh_dedicated_server.staging[each.key].ip', source)
        self.assertRegex(source, r'type\s*=\s*"A"')
        self.assertRegex(source, r'proxied\s*=\s*true')
        self.assertRegex(source, r'ttl\s*=\s*1\b')
        for setting, value in [("ssl", "strict"), ("always_use_https", "on")]:
            self.assertIn(f'data.cloudflare_zone_setting.tls["{setting}"].value == "{value}"', source)
        self.assertIn('contains(["1.2", "1.3"], data.cloudflare_zone_setting.tls["min_tls_version"].value)', source)
        self.assertIn("self.account.id == var.cloudflare_account_id", source)
        for role, label in [("gateway", "ingest-staging"), ("api", "api-staging")]:
            name = re.escape(f'"{label}.${{var.cloudflare_zone_name}}"')
            self.assertRegex(read("network.tf"), rf'{role}\s*=\s*{name}')

    def test_publication_requires_explicit_external_review(self):
        variables = read("variables.tf")
        source = read("dns.tf")
        example = read("staging.tfvars.example")
        for flag in (
            "zone_owner_verified", "ingest_rate_rule_verified", "admin_waf_verified",
            "r2_lifecycle_verified", "host_network_verified",
        ):
            self.assertRegex(variables, rf"{flag}\s*=\s*optional\(bool, false\)")
            self.assertRegex(example, rf"{flag}\s*=\s*false")
            self.assertRegex(source, rf"precondition\s*\{{\s*condition\s*=\s*[^\n]*var\.publication_verification\.{flag}\b")
        self.assertIn('trimspace(var.publication_verification.review_reference) != ""', source)
        self.assertIn("var.publication_verification.ingest_rate_rule_verified && var.publication_verification.admin_waf_verified", source)
        self.assertIn('var.publication_verification.zone_owner_verified && trimspace(var.publication_verification.review_reference) != ""', source)
        self.assertIn("cloudflare_r2_bucket.staging]", source)
        self.assertRegex(variables, r"review_reference\s*=\s*optional\(string, \"\"\)")

    def test_r2_buckets_are_managed_in_us_jurisdiction(self):
        source = read("r2.tf")
        self.assertIn('for role in ["segments", "backups", "exports"] : role => "${var.r2_bucket_prefix}-${role}"', source)
        self.assertRegex(source, r'resource "cloudflare_r2_bucket" "staging"\s*\{\s*for_each\s*=\s*local\.r2_bucket_names')
        self.assertRegex(source, r'account_id\s*=\s*var\.cloudflare_account_id')
        self.assertRegex(source, r'jurisdiction\s*=\s*"us"')
        self.assertRegex(source, r'ignore_changes\s*=\s*\[location\]')
        self.assertNotRegex(source, r'(?m)^resource "cloudflare_r2_bucket_lifecycle"')
        self.assertIn('https://${var.cloudflare_account_id}.us.r2.cloudflarestorage.com', read("outputs.tf"))

    def test_firewall_policy_has_no_permissive_ingress(self):
        template = read("templates/staging.nft.tftpl")
        self.assertIn("destroy table inet bind_staging", template)
        self.assertNotIn("flush ruleset", template)
        self.assertRegex(template, r"chain input\s*\{\s*type filter hook input priority filter; policy drop;")
        self.assertRegex(template, r"chain forward\s*\{\s*type filter hook forward priority filter; policy drop;")
        # Enumerate every rule that allows a new or established inbound flow.
        rules = []
        for line in template.splitlines():
            rule = line.partition("#")[0].strip().rstrip(";").strip()
            if re.search(r"\baccept$", rule) and rule != "type filter hook output priority filter; policy accept":
                rules.append(rule)
        self.assertCountEqual(
            rules,
            [
                'iifname "lo" accept',
                "ct state established,related accept",
                "ip protocol icmp accept",
                "meta l4proto ipv6-icmp accept",
                'iifname "${public_interface}" ip saddr @cloudflare_v4 tcp dport 443 accept',
                'iifname "${public_interface}" ip6 saddr @cloudflare_v6 tcp dport 443 accept',
                'iifname "${public_interface}" ip saddr @admin_v4 udp dport 51820 accept',
                'iifname "${wg_interface}" tcp dport 22 accept',
                'iifname "${private_interface}" ip saddr ${peer_ip} ip daddr ${private_ip} tcp dport { ${join(", ", peer_tcp_ports)} } accept',
            ],
        )
        self.assertIn("%{ if length(peer_tcp_ports) > 0 }", template)
        self.assertIn('!contains([22, 80, 443], port)', read("variables.tf"))

    def test_firewall_ranges_and_example(self):
        source = read("firewall.tf")
        self.assertIn('data "cloudflare_ip_ranges" "origin"', source)
        for family in ("ipv4", "ipv6"):
            self.assertIn(f"length(self.{family}_cidrs) > 0", source)
            self.assertIn(f"sort(distinct(data.cloudflare_ip_ranges.origin.{family}_cidrs))", source)
            self.assertIn(f'${{join(", ", cloudflare_{family})}}', read("templates/staging.nft.tftpl"))
        self.assertIn('>= 24', read("variables.tf"))
        example = read("staging.tfvars.example")
        self.assertRegex(example, r'cloudflare_zone_id\s*=\s*"REPLACE_WITH_ZONE_ID"')
        self.assertRegex(example, r'cloudflare_zone_name\s*=\s*"example.invalid"')
        self.assertIn('admin_ipv4_cidrs = ["192.0.2.10/32"]', example)
        self.assertIn("peer_tcp_ports = [7500]", example)
        self.assertIn("peer_tcp_ports = [5432, 7500, 8443]", example)
        self.assertRegex(example, r'publish_dns\s*=\s*false')
        self.assertNotRegex(example, r"(?m)^\s*(state_passphrase|api_token|api_key|application_key|application_secret|consumer_key)\s*=")


if __name__ == "__main__":
    unittest.main()
