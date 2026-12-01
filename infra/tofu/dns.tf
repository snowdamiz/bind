# Read the zone and its security settings; do not modify settings for the
# entire domain, which could also host production. Publish only when strict
# TLS, edge redirects, and the staging origins are ready.
data "cloudflare_zone" "staging" {
  count = var.publish_dns ? 1 : 0

  zone_id = var.cloudflare_zone_id

  lifecycle {
    postcondition {
      condition     = self.account.id == var.cloudflare_account_id && self.name == var.cloudflare_zone_name && self.status == "active" && !self.paused
      error_message = "The supplied zone must belong to the intended account, match the domain, be active, and have Cloudflare proxying enabled."
    }
  }
}

data "cloudflare_zone_setting" "tls" {
  for_each = var.publish_dns ? toset(["ssl", "min_tls_version", "always_use_https"]) : toset([])

  zone_id    = var.cloudflare_zone_id
  setting_id = each.key
}

resource "cloudflare_dns_record" "staging" {
  for_each = var.publish_dns ? local.dns_names : {}

  zone_id = data.cloudflare_zone.staging[0].id
  name    = each.value
  type    = "A"
  content = data.ovh_dedicated_server.staging[each.key].ip
  ttl     = 1
  proxied = true
  comment = "Bind staging: direct Mesh TLS origin (${each.key})"

  # One A record per origin. No origin reverse proxy or load balancer.
  depends_on = [ovh_vrack_dedicated_server.staging, ovh_vrack_dedicated_server_interface.staging, cloudflare_r2_bucket.staging]

  lifecycle {
    prevent_destroy = true

    # The shared zone's rulesets are owned outside this root. Never replace
    # a zone-wide ruleset just to add staging protection.
    precondition {
      condition     = var.publication_verification.zone_owner_verified && trimspace(var.publication_verification.review_reference) != ""
      error_message = "Before publishing staging DNS, record the zone owner's verified policy and a review reference."
    }
    precondition {
      condition     = var.publication_verification.ingest_rate_rule_verified && var.publication_verification.admin_waf_verified
      error_message = "Before publishing staging DNS, verify the ingest edge rate rule and admin hostname/path WAF policy with the zone owner."
    }
    precondition {
      condition     = var.publication_verification.r2_lifecycle_verified
      error_message = "Before publishing staging DNS, audit the three US R2 lifecycle configurations; segments must have no object expiration."
    }
    precondition {
      condition     = var.publication_verification.host_network_verified
      error_message = "Before publishing staging DNS, verify OVH edge firewall compatibility, host firewall, WireGuard, private listeners and direct Mesh TLS."
    }

    precondition {
      condition = (
        data.cloudflare_zone_setting.tls["ssl"].value == "strict" &&
        contains(["1.2", "1.3"], data.cloudflare_zone_setting.tls["min_tls_version"].value) &&
        data.cloudflare_zone_setting.tls["always_use_https"].value == "on"
      )
      error_message = "Before publishing staging DNS, require Full (strict) TLS, TLS 1.2 or later, and Always Use HTTPS in the zone."
    }
  }
}
