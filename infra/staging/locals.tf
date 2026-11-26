locals {
  dns_suffix = var.env_subdomain != "" ? "${var.env_subdomain}.${var.domain_name}" : var.domain_name

  hostnames = {
    ingest = "ingest.${local.dns_suffix}"
    api    = "api.${local.dns_suffix}"
    app    = "app.${local.dns_suffix}"
    admin  = "admin.${local.dns_suffix}"
    status = "status.${local.dns_suffix}"
  }

  host_fqdns = {
    for server_key in keys(var.staging_servers) :
    server_key => "${server_key}.hosts.${local.dns_suffix}"
  }

  vrack_prefix_length = split("/", var.vrack_subnet_cidr)[1]
  vrack_network_addr  = cidrhost(var.vrack_subnet_cidr, 0)

  # Deterministic, deduplicated, sorted CIDRs so OVH and Cloudflare rules produce empty plans after apply.
  normalized_admin_cidrs = sort(distinct([
    for cidr in var.admin_cidrs : trimspace(cidr)
  ]))

  normalized_bootstrap_ssh_cidrs = sort(distinct([
    for cidr in var.bootstrap_ssh_cidrs : trimspace(cidr)
  ]))

  normalized_cloudflare_ipv4_cidrs = sort(distinct([
    for cidr in var.cloudflare_ipv4_cidrs : trimspace(cidr)
  ]))

  normalized_cloudflare_ipv6_cidrs = sort(distinct([
    for cidr in var.cloudflare_ipv6_cidrs : trimspace(cidr)
  ]))

  # Cloudflare inline wirefilter IP sets work cleanly without /32 suffixes and avoid string diffs.
  cloudflare_admin_ips = sort(distinct([
    for cidr in local.normalized_admin_cidrs : trimsuffix(cidr, "/32")
  ]))

  # OVH Edge Network Firewall allows strictly 20 rules per IPv4 (sequences 0..19).
  # Every rule object carries an identical schema for clean HCL type unification.
  strict_extra_rules_by_server = {
    for server_key, server in var.staging_servers :
    server_key => concat(
      [
        for idx, cidr in local.normalized_admin_cidrs : {
          key              = "wg-${idx}"
          server_key       = server_key
          action           = "permit"
          protocol         = "udp"
          source           = cidr
          source_port      = null
          destination_port = var.wireguard_port
          tcp_option       = null
          description      = "WireGuard admin ingress from ${cidr}"
        }
      ],
      [
        for idx, cidr in local.normalized_bootstrap_ssh_cidrs : {
          key              = "ssh-bootstrap-${idx}"
          server_key       = server_key
          action           = "permit"
          protocol         = "tcp"
          source           = cidr
          source_port      = null
          destination_port = 22
          tcp_option       = null
          description      = "Temporary bootstrap SSH from ${cidr}"
        }
      ],
      var.allow_external_dns_replies ? [
        {
          key              = "udp-dns-reply"
          server_key       = server_key
          action           = "permit"
          protocol         = "udp"
          source           = null
          source_port      = 53
          destination_port = null
          tcp_option       = null
          description      = "Stateless outbound DNS reply packets"
        }
      ] : [],
      var.allow_external_ntp_replies ? [
        {
          key              = "udp-ntp-reply"
          server_key       = server_key
          action           = "permit"
          protocol         = "udp"
          source           = null
          source_port      = 123
          destination_port = null
          tcp_option       = null
          description      = "Stateless outbound NTP reply packets"
        }
      ] : [],
      var.allow_icmp ? [
        {
          key              = "icmp"
          server_key       = server_key
          action           = "permit"
          protocol         = "icmp"
          source           = null
          source_port      = null
          destination_port = null
          tcp_option       = null
          description      = "ICMP for PMTUD and diagnostics"
        }
      ] : []
    )
  }

  firewall_rules_by_server = {
    for server_key, server in var.staging_servers :
    server_key => (
      server.ingress_enabled && var.edge_firewall_restrict_https_to_cloudflare_ipv4
      ? concat(
        [
          for idx, cidr in local.normalized_cloudflare_ipv4_cidrs : {
            key              = "cf-https-${idx}"
            server_key       = server_key
            sequence         = idx
            action           = "permit"
            protocol         = "tcp"
            source           = cidr
            source_port      = null
            destination_port = 443
            tcp_option       = null
            description      = "Cloudflare IPv4 HTTPS/gRPC ingress from ${cidr}"
          }
        ],
        [
          {
            key              = "tcp-established"
            server_key       = server_key
            sequence         = length(local.normalized_cloudflare_ipv4_cidrs)
            action           = "permit"
            protocol         = "tcp"
            source           = null
            source_port      = null
            destination_port = null
            tcp_option       = "established"
            description      = "Stateless outbound TCP reply packets"
          }
        ],
        [
          for idx, rule in local.strict_extra_rules_by_server[server_key] : merge(rule, {
            sequence = length(local.normalized_cloudflare_ipv4_cidrs) + 1 + idx
          })
        ],
        [
          {
            key              = "default-deny-ipv4"
            server_key       = server_key
            sequence         = 19
            action           = "deny"
            protocol         = "ipv4"
            source           = null
            source_port      = null
            destination_port = null
            tcp_option       = null
            description      = "Default deny all remaining inbound IPv4 traffic"
          }
        ]
      )
      : concat(
        [
          {
            key              = "tcp-established"
            server_key       = server_key
            sequence         = 0
            action           = "permit"
            protocol         = "tcp"
            source           = null
            source_port      = null
            destination_port = null
            tcp_option       = "established"
            description      = "Stateless outbound TCP reply packets"
          }
        ],
        var.allow_external_dns_replies ? [
          {
            key              = "udp-dns-reply"
            server_key       = server_key
            sequence         = 1
            action           = "permit"
            protocol         = "udp"
            source           = null
            source_port      = 53
            destination_port = null
            tcp_option       = null
            description      = "Stateless outbound DNS reply packets"
          }
        ] : [],
        var.allow_external_ntp_replies ? [
          {
            key              = "udp-ntp-reply"
            server_key       = server_key
            sequence         = 2
            action           = "permit"
            protocol         = "udp"
            source           = null
            source_port      = 123
            destination_port = null
            tcp_option       = null
            description      = "Stateless outbound NTP reply packets"
          }
        ] : [],
        var.allow_icmp ? [
          {
            key              = "icmp"
            server_key       = server_key
            sequence         = 3
            action           = "permit"
            protocol         = "icmp"
            source           = null
            source_port      = null
            destination_port = null
            tcp_option       = null
            description      = "ICMP for PMTUD and diagnostics"
          }
        ] : [],
        server.ingress_enabled ? [
          {
            key              = "https-origin"
            server_key       = server_key
            sequence         = 4
            action           = "permit"
            protocol         = "tcp"
            source           = null
            source_port      = null
            destination_port = 443
            tcp_option       = null
            description      = "HTTPS/gRPC to Envoy (host nftables + Cloudflare AOP enforce Cloudflare-only pulls)"
          }
        ] : [],
        [
          for idx, cidr in local.normalized_admin_cidrs : {
            key              = "wg-${idx}"
            server_key       = server_key
            sequence         = 5 + idx
            action           = "permit"
            protocol         = "udp"
            source           = cidr
            source_port      = null
            destination_port = var.wireguard_port
            tcp_option       = null
            description      = "WireGuard admin ingress from ${cidr}"
          }
        ],
        [
          for idx, cidr in local.normalized_bootstrap_ssh_cidrs : {
            key              = "ssh-bootstrap-${idx}"
            server_key       = server_key
            sequence         = 12 + idx
            action           = "permit"
            protocol         = "tcp"
            source           = cidr
            source_port      = null
            destination_port = 22
            tcp_option       = null
            description      = "Temporary bootstrap SSH from ${cidr}"
          }
        ],
        [
          {
            key              = "default-deny-ipv4"
            server_key       = server_key
            sequence         = 19
            action           = "deny"
            protocol         = "ipv4"
            source           = null
            source_port      = null
            destination_port = null
            tcp_option       = null
            description      = "Default deny all remaining inbound IPv4 traffic"
          }
        ]
      )
    )
  }

  firewall_rules = merge([
    for server_key, rules in local.firewall_rules_by_server : {
      for rule in rules :
      "${server_key}:${rule.key}" => rule
    }
  ]...)

  r2_bucket_names = {
    segments = "${var.r2_bucket_prefix}-segments"
    backups  = "${var.r2_bucket_prefix}-backups"
    exports  = "${var.r2_bucket_prefix}-exports"
  }

  r2_us_s3_endpoint = "https://${var.cloudflare_account_id}.us.r2.cloudflarestorage.com"
}
