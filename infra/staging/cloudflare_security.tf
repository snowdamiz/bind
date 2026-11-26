# Cloudflare zone TLS/protocol hardening, Authenticated Origin Pulls, WAF, and
# ingest rate-limiting rules (Sections 3, 14, 15).
#
# Note: Cloudflare allows only one zone-level ruleset per phase. If staging shares
# a Cloudflare zone with production, set manage_zone_settings, manage_waf_rules,
# and manage_rate_limit_rules to false here and own zone-wide rules in production.

locals {
  cloudflare_zone_settings = {
    ssl                      = "strict"
    min_tls_version          = "1.2"
    tls_1_3                  = "on"
    always_use_https         = "on"
    http2                    = "on"
    http3                    = "on"
    automatic_https_rewrites = "on"
  }

  admin_waf_expression = format(
    "(http.host eq \"%s\" and not (ip.src in {%s}))",
    local.hostnames.admin,
    join(" ", local.cloudflare_admin_ips)
  )

  admin_path_pin_expression = format(
    "(starts_with(http.request.uri.path, \"/v1/admin/\") and http.host ne \"%s\")",
    local.hostnames.admin
  )
}

resource "cloudflare_zone_setting" "staging" {
  for_each = var.manage_zone_settings ? local.cloudflare_zone_settings : {}

  zone_id    = local.cloudflare_zone_id
  setting_id = each.key
  value      = each.value
}

# Authenticated Origin Pulls: Envoy rejects any origin connection lacking Cloudflare's client cert (Section 14).
resource "cloudflare_authenticated_origin_pulls_settings" "staging" {
  count = var.manage_zone_settings ? 1 : 0

  zone_id = local.cloudflare_zone_id
  enabled = true
}

# Custom WAF rules (Section 14):
#   1. Restrict admin.<staging_domain> to the founder's fixed IPv4 addresses.
#   2. Block /v1/admin/* on any hostname other than admin.<staging_domain>.
resource "cloudflare_ruleset" "waf_custom" {
  count = var.manage_waf_rules ? 1 : 0

  zone_id     = local.cloudflare_zone_id
  name        = "Bind ${var.environment} custom WAF rules"
  description = "Restrict admin console hostname and /v1/admin/* routes (Section 14)"
  kind        = "zone"
  phase       = "http_request_firewall_custom"

  rules = [
    {
      ref         = "bind_${var.environment}_admin_host_allowlist"
      description = "Allow ${local.hostnames.admin} only from founder admin CIDRs"
      enabled     = true
      expression  = local.admin_waf_expression
      action      = "block"
    },
    {
      ref         = "bind_${var.environment}_admin_path_host_pin"
      description = "Block /v1/admin/* on all hostnames except ${local.hostnames.admin}"
      enabled     = true
      expression  = local.admin_path_pin_expression
      action      = "block"
    }
  ]
}

# Edge rate-limiting rule in front of gateway token buckets (Section 14).
# Default window (period = 10, mitigation_timeout = 10, path-only expression) works on
# Cloudflare Free, Pro, Business, and Enterprise plans.
resource "cloudflare_ruleset" "rate_limits" {
  count = var.manage_rate_limit_rules ? 1 : 0

  zone_id     = local.cloudflare_zone_id
  name        = "Bind ${var.environment} ingest rate limits"
  description = "Per-IP edge rate limit in front of gateway token buckets (Section 14)"
  kind        = "zone"
  phase       = "http_ratelimit"

  rules = [
    {
      ref         = "bind_${var.environment}_ingest_ip_ratelimit"
      description = "Rate limit ingest endpoints (/v1/batch and /otlp/) per source IP"
      enabled     = true
      expression  = "(starts_with(http.request.uri.path, \"/v1/batch\") or starts_with(http.request.uri.path, \"/otlp/\"))"
      action      = "block"

      ratelimit = {
        characteristics     = ["cf.colo.id", "ip.src"]
        period              = var.ingest_rate_limit_period_seconds
        requests_per_period = var.ingest_rate_limit_requests_per_period
        mitigation_timeout  = var.ingest_rate_limit_mitigation_timeout_seconds
      }
    }
  ]
}
