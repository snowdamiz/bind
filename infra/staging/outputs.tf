output "vrack_service_name" {
  description = "OVHcloud vRack service name connecting the staging servers."
  value       = local.vrack_service_name
}

output "vrack_subnet_cidr" {
  description = "Private RFC1918 IPv4 CIDR allocated on the vRack for host-to-host TLS traffic."
  value       = var.vrack_subnet_cidr
}

output "staging_servers" {
  description = "Resolved OVHcloud dedicated server metadata and private vRack assignments."
  value = {
    for server_key, server in var.staging_servers :
    server_key => {
      service_name        = server.service_name
      display_name        = server.display_name
      role                = server.role
      hardware_profile    = server.hardware_profile
      ingress_enabled     = server.ingress_enabled
      public_ipv4         = data.ovh_dedicated_server.staging[server_key].ip
      public_ip_block     = ovh_ip_firewall.staging[server_key].ip
      host_fqdn           = var.create_host_dns_records ? local.host_fqdns[server_key] : null
      vrack_private_ipv4  = server.vrack_private_ipv4
      vrack_interface_id  = ovh_vrack_dedicated_server_interface.staging[server_key].interface_id
      datacenter          = data.ovh_dedicated_server.staging[server_key].datacenter
      region              = data.ovh_dedicated_server.staging[server_key].region
      link_speed_mbps     = data.ovh_dedicated_server.staging[server_key].link_speed
      commercial_range    = data.ovh_dedicated_server.staging[server_key].commercial_range
      firewall_rule_count = length(local.firewall_rules_by_server[server_key])
    }
  }
}

output "dns_hostnames" {
  description = "Public and operational DNS hostnames provisioned for staging."
  value = {
    ingest = local.hostnames.ingest
    api    = local.hostnames.api
    app    = local.hostnames.app
    admin  = local.hostnames.admin
    status = var.status_page_cname != null ? local.hostnames.status : null
    hosts  = var.create_host_dns_records ? local.host_fqdns : {}
  }
}

output "cloudflare_zone_id" {
  description = "Cloudflare Zone ID used for staging DNS and edge rules."
  value       = local.cloudflare_zone_id
}

output "r2" {
  description = "Cloudflare R2 US-jurisdiction S3 endpoint and bucket names."
  value = {
    jurisdiction = "us"
    s3_endpoint  = local.r2_us_s3_endpoint
    buckets      = local.r2_bucket_names
  }
}

output "firewall_summary" {
  description = "Per-server OVH Edge Network Firewall rule table for operator review and audit evidence."
  value = {
    for server_key, rules in local.firewall_rules_by_server :
    server_key => [
      for rule in rules : {
        sequence         = rule.sequence
        action           = rule.action
        protocol         = rule.protocol
        source           = rule.source
        source_port      = rule.source_port
        destination_port = rule.destination_port
        tcp_option       = rule.tcp_option
        description      = rule.description
      }
    ]
  }
}

output "ansible_handoff" {
  description = "Structured infrastructure contract consumed by T0.4.3 Ansible host configuration (WireGuard, nftables, Envoy, ClickHouse, Postgres)."
  value = {
    environment              = var.environment
    vrack_service_name       = local.vrack_service_name
    vrack_subnet_cidr        = var.vrack_subnet_cidr
    wireguard_port           = var.wireguard_port
    admin_cidrs              = local.normalized_admin_cidrs
    cloudflare_ipv4_cidrs    = local.normalized_cloudflare_ipv4_cidrs
    cloudflare_ipv6_cidrs    = local.normalized_cloudflare_ipv6_cidrs
    r2_us_s3_endpoint        = local.r2_us_s3_endpoint
    r2_buckets               = local.r2_bucket_names
    public_hostnames         = local.hostnames
    authenticated_origin_tls = var.manage_zone_settings
    hosts = {
      for server_key, server in var.staging_servers :
      server_key => {
        service_name       = server.service_name
        display_name       = server.display_name
        role               = server.role
        ingress_enabled    = server.ingress_enabled
        public_ipv4        = data.ovh_dedicated_server.staging[server_key].ip
        host_fqdn          = var.create_host_dns_records ? local.host_fqdns[server_key] : null
        vrack_private_ipv4 = server.vrack_private_ipv4
        vrack_prefix       = tonumber(local.vrack_prefix_length)
      }
    }
  }
}
