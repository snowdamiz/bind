# Read-only lookup of the two founder-ordered OVHcloud US Rise servers (T0.4.1).
# Keeping dedicated servers as data sources prevents accidental hardware re-ordering,
# OS reinstalls, or server termination from OpenTofu while guaranteeing clean plans.
data "ovh_dedicated_server" "staging" {
  for_each     = var.staging_servers
  service_name = each.value.service_name
}

check "staging_server_invariants" {
  assert {
    condition = alltrue([
      for k, s in var.staging_servers :
      cidrhost("${s.vrack_private_ipv4}/${local.vrack_prefix_length}", 0) == local.vrack_network_addr
    ])
    error_message = "Every server's vrack_private_ipv4 must belong to vrack_subnet_cidr (${var.vrack_subnet_cidr})."
  }

  assert {
    condition = alltrue([
      for k, d in data.ovh_dedicated_server.staging :
      d.state == "ok"
    ])
    error_message = "All staging OVHcloud dedicated servers must be in state \"ok\" before applying network configuration."
  }

  assert {
    condition = (
      data.ovh_dedicated_server.staging["app"].region == data.ovh_dedicated_server.staging["data"].region
    )
    error_message = "Staging app and data servers are in different OVHcloud regions; Section 15 notes vRack cross-site connectivity between Vint Hill and Hillsboro is unverified."
  }
}
