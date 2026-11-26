# Cloudflare DNS zone lookup and records for staging (Sections 13, 14, 15, 19).

data "cloudflare_zone" "staging" {
  count = var.cloudflare_zone_id == null ? 1 : 0

  filter = {
    name = var.domain_name
    account = {
      id = var.cloudflare_account_id
    }
  }
}

locals {
  cloudflare_zone_id = (
    var.cloudflare_zone_id != null
    ? var.cloudflare_zone_id
    : data.cloudflare_zone.staging[0].id
  )

  # Proxied service endpoints. Using full FQDNs avoids plan diffs against Cloudflare v5 API responses.
  service_dns_records = {
    ingest = {
      name    = local.hostnames.ingest
      type    = "A"
      content = data.ovh_dedicated_server.staging["app"].ip
      proxied = true
      ttl     = 1
      comment = "Bind ${var.environment} ingest endpoint (Envoy HTTPS + OTLP/gRPC)"
    }
    api = {
      name    = local.hostnames.api
      type    = "A"
      content = data.ovh_dedicated_server.staging["app"].ip
      proxied = true
      ttl     = 1
      comment = "Bind ${var.environment} API and WebSocket endpoint"
    }
    app = {
      name    = local.hostnames.app
      type    = var.app_pages_cname != null ? "CNAME" : "A"
      content = var.app_pages_cname != null ? var.app_pages_cname : data.ovh_dedicated_server.staging["app"].ip
      proxied = true
      ttl     = 1
      comment = "Bind ${var.environment} web app"
    }
    admin = {
      name    = local.hostnames.admin
      type    = var.admin_pages_cname != null ? "CNAME" : "A"
      content = var.admin_pages_cname != null ? var.admin_pages_cname : data.ovh_dedicated_server.staging["app"].ip
      proxied = true
      ttl     = 1
      comment = "Bind ${var.environment} admin console (IP-restricted by Cloudflare WAF)"
    }
  }
}

resource "cloudflare_dns_record" "service_endpoints" {
  for_each = local.service_dns_records

  zone_id = local.cloudflare_zone_id
  name    = each.value.name
  type    = each.value.type
  content = each.value.content
  proxied = each.value.proxied
  ttl     = each.value.ttl
  comment = each.value.comment
}

# External status page must remain unproxied so it stays up during an OVHcloud or Cloudflare issue (Section 15).
resource "cloudflare_dns_record" "status" {
  count = var.status_page_cname != null ? 1 : 0

  zone_id = local.cloudflare_zone_id
  name    = local.hostnames.status
  type    = "CNAME"
  content = var.status_page_cname
  proxied = false
  ttl     = var.unproxied_dns_ttl
  comment = "Bind ${var.environment} external status page (intentionally unproxied per Section 15)"
}

# Direct unproxied host records for WireGuard peer endpoints and Ansible inventory (T0.4.3).
resource "cloudflare_dns_record" "hosts" {
  for_each = var.create_host_dns_records ? var.staging_servers : {}

  zone_id = local.cloudflare_zone_id
  name    = local.host_fqdns[each.key]
  type    = "A"
  content = data.ovh_dedicated_server.staging[each.key].ip
  proxied = false
  ttl     = var.unproxied_dns_ttl
  comment = "Bind ${var.environment} ${each.key} host direct IPv4 for WireGuard and Ansible"
}
