# OVHcloud Edge Network Firewall for both staging dedicated servers (Sections 14 & 15).
#
# Key OVHcloud constraints enforced here:
#   - Strictly 20 rules max per IPv4 (sequences 0..19).
#   - Stateless & inbound-only from outside OVHcloud's network; sequence 19 denies
#     all remaining IPv4 traffic, so outbound TCP/DNS/NTP replies are explicitly allowed.
#   - IPv4-only and external-to-OVH only: T0.4.3 MUST also configure stateful host
#     nftables (IPv4 + IPv6, Cloudflare CIDR allowlist on 443, vRack rules) and
#     Envoy Authenticated Origin Pulls (mTLS).

resource "ovh_ip_firewall" "staging" {
  for_each = var.staging_servers

  ip             = coalesce(each.value.public_ip_block, "${data.ovh_dedicated_server.staging[each.key].ip}/32")
  ip_on_firewall = data.ovh_dedicated_server.staging[each.key].ip
  enabled        = true

  lifecycle {
    precondition {
      condition     = length(local.firewall_rules_by_server[each.key]) <= 20
      error_message = "OVHcloud Edge Network Firewall supports at most 20 rules per IP; server '${each.key}' computed ${length(local.firewall_rules_by_server[each.key])} rules. Reduce CIDRs or disable edge_firewall_restrict_https_to_cloudflare_ipv4."
    }

    precondition {
      condition = (
        length(distinct([for r in local.firewall_rules_by_server[each.key] : r.sequence])) == length(local.firewall_rules_by_server[each.key]) &&
        alltrue([for r in local.firewall_rules_by_server[each.key] : r.sequence >= 0 && r.sequence <= 19])
      )
      error_message = "Firewall rule sequences for server '${each.key}' must be unique integers in 0..19."
    }
  }
}

resource "ovh_ip_firewall_rule" "staging" {
  for_each = local.firewall_rules

  ip               = ovh_ip_firewall.staging[each.value.server_key].ip
  ip_on_firewall   = ovh_ip_firewall.staging[each.value.server_key].ip_on_firewall
  sequence         = each.value.sequence
  action           = each.value.action
  protocol         = each.value.protocol
  source           = each.value.source
  source_port      = each.value.source_port
  destination_port = each.value.destination_port
  tcp_option       = each.value.tcp_option
}
