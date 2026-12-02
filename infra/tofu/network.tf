# The founder orders two Rise servers (T0.4.1). Lookup, not an ordering or
# reinstall resource: this project must never buy or terminate bare metal.
data "ovh_dedicated_server" "staging" {
  for_each = var.servers

  service_name = each.value.service_name

  lifecycle {
    postcondition {
      condition     = self.state == "ok"
      error_message = "The delivered server must be in state ok before configuring staging networking."
    }
    postcondition {
      condition     = self.datacenter == var.expected_datacenter
      error_message = "Both staging servers must belong to the confirmed US datacenter."
    }
    postcondition {
      condition     = can(cidrnetmask("${self.ip}/32")) && self.server_id > 0
      error_message = "The server must have a main IPv4 address and an assigned server ID."
    }
    postcondition {
      condition = each.value.vrack_interface_id == null ? length(self.vnis) == 0 : (
        contains(self.enabled_vrack_vnis, each.value.vrack_interface_id) ||
        contains(self.enabled_vrack_aggregation_vnis, each.value.vrack_interface_id)
      )
      error_message = "For legacy networking omit the VNI; otherwise select an enabled vRack VNI on this server."
    }
  }
}

# In the existing-vRack path also verify it exists in the US account.
data "ovh_vrack" "existing" {
  count = var.vrack.existing_service_name == null ? 0 : 1

  service_name = var.vrack.existing_service_name
}

# A new vRack is an OVH order even when free. Only created if an explicit
# catalog plan is provided; do not create order carts during planning.
resource "ovh_vrack" "staging" {
  count = var.vrack.plan == null ? 0 : 1

  ovh_subsidiary = "US"
  name           = "bind-staging"
  description    = "Dedicated private network for the two staging servers"

  plan {
    plan_code    = var.vrack.plan.plan_code
    duration     = var.vrack.plan.duration
    pricing_mode = var.vrack.plan.pricing_mode
  }

  depends_on = [data.ovh_dedicated_server.staging]

  lifecycle {
    prevent_destroy = true

    precondition {
      condition     = local.distinct_servers
      error_message = "The staging origins must have distinct numeric server IDs and main IPv4 addresses."
    }
  }
}

locals {
  vrack_service_name = var.vrack.existing_service_name != null ? data.ovh_vrack.existing[0].service_name : ovh_vrack.staging[0].service_name

  distinct_servers = (
    length(distinct([for server in data.ovh_dedicated_server.staging : server.server_id])) == 2 &&
    length(distinct([for server in data.ovh_dedicated_server.staging : server.ip])) == 2
  )

  private_ipv4 = {
    gateway = cidrhost(var.vrack_cidr, 10)
    api     = cidrhost(var.vrack_cidr, 11)
  }
  peer = {
    gateway = "api"
    api     = "gateway"
  }
  dns_names = {
    gateway = "ingest-staging.${var.cloudflare_zone_name}"
    api     = "api-staging.${var.cloudflare_zone_name}"
  }
}

# Legacy and configurable-network servers have different attachment APIs.
# Choose from the input (known at plan time), never from a guessed VNI.
resource "ovh_vrack_dedicated_server" "staging" {
  for_each = { for role, server in var.servers : role => server if server.vrack_interface_id == null }

  service_name = local.vrack_service_name
  server_id    = tostring(data.ovh_dedicated_server.staging[each.key].server_id)

  lifecycle {
    prevent_destroy = true

    precondition {
      condition     = local.distinct_servers
      error_message = "The staging origins must have distinct numeric server IDs and main IPv4 addresses."
    }
  }
}

resource "ovh_vrack_dedicated_server_interface" "staging" {
  for_each = { for role, server in var.servers : role => server if server.vrack_interface_id != null }

  service_name = local.vrack_service_name
  interface_id = each.value.vrack_interface_id

  depends_on = [data.ovh_dedicated_server.staging]

  lifecycle {
    prevent_destroy = true

    precondition {
      condition     = local.distinct_servers
      error_message = "The staging origins must have distinct numeric server IDs and main IPv4 addresses."
    }

    # The selected VNI must be free or already attached to this exact vRack.
    # Use the resolved service name so repeat plans also work for a vRack
    # originally created by this root. Never detach/reassign a foreign VNI.
    precondition {
      condition = length([
        for vni in data.ovh_dedicated_server.staging[each.key].vnis : vni
        if vni.uuid == each.value.vrack_interface_id && (
          vni.vrack == null || vni.vrack == "" || vni.vrack == local.vrack_service_name
        )
      ]) == 1
      error_message = "The selected VNI must be unattached or already attached to the intended staging vRack; a foreign attachment is not permitted."
    }
  }
}
