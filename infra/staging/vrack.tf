# OVHcloud vRack private network connecting the two staging servers (Section 15).
# If existing_vrack_service_name is supplied, OpenTofu reuses it without placing an order.
# Otherwise, OpenTofu provisions a new free vRack via the OVHcloud US order workflow.

data "ovh_order_cart" "vrack" {
  count          = var.existing_vrack_service_name == null ? 1 : 0
  ovh_subsidiary = var.ovh_subsidiary
}

data "ovh_order_cart_product_plan" "vrack" {
  count          = var.existing_vrack_service_name == null ? 1 : 0
  cart_id        = data.ovh_order_cart.vrack[0].id
  price_capacity = "renew"
  product        = "vrack"
  plan_code      = "vrack"
}

resource "ovh_vrack" "staging" {
  count          = var.existing_vrack_service_name == null ? 1 : 0
  ovh_subsidiary = data.ovh_order_cart.vrack[0].ovh_subsidiary
  name           = var.vrack_name
  description    = var.vrack_description

  plan {
    duration     = data.ovh_order_cart_product_plan.vrack[0].selected_price[0].duration
    plan_code    = data.ovh_order_cart_product_plan.vrack[0].plan_code
    pricing_mode = data.ovh_order_cart_product_plan.vrack[0].selected_price[0].pricing_mode
  }

  lifecycle {
    prevent_destroy = true
  }
}

locals {
  vrack_service_name = (
    var.existing_vrack_service_name != null
    ? var.existing_vrack_service_name
    : ovh_vrack.staging[0].service_name
  )
}

# Modern OVHcloud US Rise servers expose configurable virtual network interfaces (VNIs)
# and must be attached via ovh_vrack_dedicated_server_interface (not the legacy resource).
resource "ovh_vrack_dedicated_server_interface" "staging" {
  for_each = var.staging_servers

  service_name = local.vrack_service_name
  interface_id = (
    each.value.vrack_interface_id != null
    ? each.value.vrack_interface_id
    : (
      each.value.vrack_interface_mode == "aggregation"
      ? try(data.ovh_dedicated_server.staging[each.key].enabled_vrack_aggregation_vnis[0], "")
      : try(data.ovh_dedicated_server.staging[each.key].enabled_vrack_vnis[0], "")
    )
  )

  lifecycle {
    precondition {
      condition = (
        cidrhost("${each.value.vrack_private_ipv4}/${local.vrack_prefix_length}", 0) == local.vrack_network_addr
      )
      error_message = "Server '${each.key}' vrack_private_ipv4 (${each.value.vrack_private_ipv4}) is outside vrack_subnet_cidr (${var.vrack_subnet_cidr})."
    }

    precondition {
      condition = (
        each.value.vrack_interface_id != null || (
          each.value.vrack_interface_mode == "aggregation"
          ? length(data.ovh_dedicated_server.staging[each.key].enabled_vrack_aggregation_vnis) > 0
          : length(data.ovh_dedicated_server.staging[each.key].enabled_vrack_vnis) > 0
        )
      )
      error_message = "Server '${each.key}' (${each.value.service_name}) has no enabled vRack VNI for mode '${each.value.vrack_interface_mode}'. Enable a vRack interface in OVHcloud or set vrack_interface_id."
    }
  }
}
