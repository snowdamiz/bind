output "vrack_service_name" {
  description = "Dedicated staging vRack service name."
  value       = local.vrack_service_name
}

output "host_inventory" {
  description = "Handoff to T0.4.3: configure private addresses with the listed prefix, no default route via vRack; install Mesh TLS, WireGuard and the firewall."
  value = {
    for role, server in var.servers : role => {
      service_name       = server.service_name
      server_id          = data.ovh_dedicated_server.staging[role].server_id
      vrack_interface_id = server.vrack_interface_id
      public_ipv4        = data.ovh_dedicated_server.staging[role].ip
      private_ipv4       = "${local.private_ipv4[role]}/24"
      public_interface   = server.public_interface
      private_interface  = server.private_interface
      wg_interface       = server.wg_interface
      wireguard_port     = 51820
      peer_ipv4          = local.private_ipv4[local.peer[role]]
      peer_tcp_ports     = server.peer_tcp_ports
      tls_hostname       = local.dns_names[role]
      tls_port           = 443
    }
  }

  precondition {
    condition     = local.distinct_servers
    error_message = "The two staging origins must have distinct numeric server IDs and main IPv4 addresses."
  }
}

output "nftables_by_host" {
  description = "Reviewed per-role firewall files for T0.4.3. Not applied by OpenTofu."
  value       = local.host_firewalls
  sensitive   = true
}

output "origin_https_urls" {
  description = "Intended public HTTPS URLs, published only when publish_dns is true."
  value       = { for role, name in local.dns_names : role => "https://${name}" }
}

output "dns_published" {
  description = "Whether the configuration manages the two public staging DNS records."
  value       = var.publish_dns
}

output "r2" {
  description = "Handoff to T0.4.3/T0.4.4: managed bucket names and the guaranteed US-jurisdiction S3 endpoint (no credentials)."
  value = {
    jurisdiction = "us"
    s3_endpoint  = "https://${var.cloudflare_account_id}.us.r2.cloudflarestorage.com"
    buckets      = { for role, bucket in cloudflare_r2_bucket.staging : role => bucket.name }
  }
}
