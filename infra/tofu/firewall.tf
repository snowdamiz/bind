# Refresh the public Cloudflare network allowlists at plan time. The staged
# nftables output is consumed by host configuration, never applied by Tofu.
data "cloudflare_ip_ranges" "origin" {
  lifecycle {
    postcondition {
      condition = (
        length(self.ipv4_cidrs) > 0 &&
        length(self.ipv6_cidrs) > 0 &&
        alltrue([
          for cidr in self.ipv4_cidrs :
          try(can(cidrnetmask(cidr)) && tonumber(split("/", cidr)[1]) > 0, false)
        ]) &&
        alltrue([
          for cidr in self.ipv6_cidrs :
          try(can(cidrhost(cidr, 0)) && can(regex(":", cidr)) && tonumber(split("/", cidr)[1]) > 0, false)
        ])
      )
      error_message = "Cloudflare must return nonempty, restricted IPv4 and IPv6 network ranges."
    }
  }
}

locals {
  host_firewalls = {
    for role, server in var.servers : role => templatefile("${path.module}/templates/staging.nft.tftpl", {
      public_interface  = server.public_interface
      private_interface = server.private_interface
      wg_interface      = server.wg_interface
      private_ip        = local.private_ipv4[role]
      peer_ip           = local.private_ipv4[local.peer[role]]
      peer_tcp_ports    = sort([for port in server.peer_tcp_ports : tostring(port)])
      cloudflare_ipv4   = sort(distinct(data.cloudflare_ip_ranges.origin.ipv4_cidrs))
      cloudflare_ipv6   = sort(distinct(data.cloudflare_ip_ranges.origin.ipv6_cidrs))
      admin_ipv4        = sort(tolist(var.admin_ipv4_cidrs))
    })
  }
}
