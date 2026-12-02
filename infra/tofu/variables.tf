variable "state_passphrase" {
  description = "High-entropy state/plan encryption key, supplied out of band as TF_VAR_state_passphrase."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = length(var.state_passphrase) >= 32
    error_message = "Supply a staging-specific encryption passphrase of at least 32 characters."
  }
}

variable "servers" {
  description = "The two founder-ordered OVHcloud US Rise servers. A null vrack_interface_id selects legacy vRack networking; otherwise supply its enabled vRack VNI UUID."
  type = map(object({
    service_name       = string
    vrack_interface_id = optional(string)
    public_interface   = string
    private_interface  = string
    wg_interface       = optional(string, "wg0")
    peer_tcp_ports     = optional(set(number), [])
  }))
  nullable = false

  validation {
    condition = (
      toset(keys(var.servers)) == toset(["gateway", "api"]) &&
      length(distinct([for server in values(var.servers) : lower(server.service_name)])) == 2 &&
      alltrue([for server in values(var.servers) : trimspace(server.service_name) != ""])
    )
    error_message = "Specify exactly two distinct delivered services, keyed gateway and api."
  }

  validation {
    condition = alltrue([
      for server in values(var.servers) :
      server.vrack_interface_id == null ? true : can(regex("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$", server.vrack_interface_id))
    ])
    error_message = "Each vRack interface ID must be null (legacy) or a VNI UUID."
  }

  validation {
    condition = alltrue([
      for server in values(var.servers) :
      length(distinct([server.public_interface, server.private_interface, server.wg_interface])) == 3 &&
      alltrue([
        for iface in [server.public_interface, server.private_interface, server.wg_interface] :
        iface != "lo" && can(regex("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$", iface))
      ])
    ])
    error_message = "Each host needs distinct literal public, vRack and WireGuard interface names (not lo or wildcards)."
  }

  validation {
    condition = alltrue(flatten([
      for server in values(var.servers) : [
        for port in server.peer_tcp_ports :
        port >= 1 && port <= 65535 && floor(port) == port && !contains([22, 80, 443], port)
      ]
    ]))
    error_message = "Peer ports must be integer TCP ports in 1..65535, excluding SSH, HTTP and public TLS."
  }
}

variable "expected_datacenter" {
  description = "The actual OVH datacenter code for both servers, confirmed by the founder to be in Vint Hill VA or Hillsboro OR."
  type        = string
  nullable    = false

  validation {
    condition     = trimspace(var.expected_datacenter) != ""
    error_message = "Specify the US datacenter code returned for the delivered servers."
  }
}

variable "vrack" {
  description = "Use an existing dedicated staging vRack or explicitly supply the verified US order plan of a new one (never both)."
  type = object({
    existing_service_name = optional(string)
    plan = optional(object({
      plan_code    = string
      duration     = string
      pricing_mode = string
    }))
  })
  nullable = false

  validation {
    condition = (
      (var.vrack.existing_service_name != null) != (var.vrack.plan != null) &&
      (var.vrack.existing_service_name == null ? true : can(regex("^pn-[0-9]+$", var.vrack.existing_service_name))) &&
      (var.vrack.plan == null ? true : (
        trimspace(var.vrack.plan.plan_code) != "" &&
        trimspace(var.vrack.plan.duration) != "" &&
        trimspace(var.vrack.plan.pricing_mode) != ""
      ))
    )
    error_message = "Supply an existing vRack service name or a complete catalog plan for a new vRack."
  }
}

variable "vrack_cidr" {
  description = "An unused RFC1918 IPv4 /24 dedicated to these two hosts. No private gateway or public route is provisioned."
  type        = string
  default     = "10.42.0.0/24"
  nullable    = false

  validation {
    condition = try(
      cidrnetmask(var.vrack_cidr) == "255.255.255.0" &&
      cidrhost(var.vrack_cidr, 0) == split("/", var.vrack_cidr)[0] &&
      can(regex("^(10\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.|192\\.168\\.)", var.vrack_cidr)),
      false
    )
    error_message = "Choose a canonical RFC1918 IPv4 /24 network, with no overlap with existing networks."
  }
}

variable "admin_ipv4_cidrs" {
  description = "Founder-approved public IPv4 source CIDRs for WireGuard UDP handshakes only (prefer /32). No public SSH."
  type        = set(string)
  nullable    = false

  validation {
    condition = length(var.admin_ipv4_cidrs) > 0 && alltrue([
      for cidr in var.admin_ipv4_cidrs : try(
        can(cidrnetmask(cidr)) &&
        cidrhost(cidr, 0) == split("/", cidr)[0] &&
        tonumber(split("/", cidr)[1]) >= 24,
        false
      )
    ])
    error_message = "Supply one or more canonical IPv4 CIDRs with prefix length /24 or narrower (prefer /32)."
  }
}

variable "cloudflare_zone_id" {
  description = "ID of the founder's existing Cloudflare DNS zone."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[0-9a-fA-F]{32}$", var.cloudflare_zone_id))
    error_message = "Specify the actual 32-character Cloudflare zone ID."
  }
}

variable "cloudflare_account_id" {
  description = "Cloudflare account owning the staging zone and all three US-jurisdiction R2 buckets."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.cloudflare_account_id))
    error_message = "Specify the actual lowercase 32-character Cloudflare account ID."
  }
}

variable "r2_bucket_prefix" {
  description = "Staging-only prefix for the segments, backups and exports buckets. Use the exact existing prefix when adopting founder-created buckets."
  type        = string
  default     = "bind-staging"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,43}[a-z0-9]$", var.r2_bucket_prefix))
    error_message = "The staging R2 prefix must be 3 to 45 lowercase alphanumeric/hyphen characters."
  }
}

variable "r2_location_hint" {
  description = "Optional best-effort US location hint for new R2 buckets only. Jurisdiction is independently fixed to us."
  type        = string
  default     = null

  validation {
    condition     = var.r2_location_hint == null ? true : contains(["enam", "wnam"], var.r2_location_hint)
    error_message = "Use null, enam or wnam for the location hint."
  }
}

variable "cloudflare_zone_name" {
  description = "Expected zone DNS name (no scheme, wildcard, or trailing dot). Only staging names inside this zone are managed."
  type        = string
  nullable    = false

  validation {
    condition = (
      length(var.cloudflare_zone_name) <= 238 &&
      can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$", var.cloudflare_zone_name))
    )
    error_message = "Specify the lowercase DNS name of the existing Cloudflare zone."
  }
}

variable "publish_dns" {
  description = "Enable only after host, edge policy and R2 lifecycle verification (see publication_verification and README)."
  type        = bool
  default     = false
  nullable    = false
}

variable "publication_verification" {
  description = "Explicit external operator attestations for this exact staging deployment. All must be confirmed before DNS publication. Reverify after policy or host changes; these are not live provider checks."
  type = object({
    zone_owner_verified       = optional(bool, false)
    ingest_rate_rule_verified = optional(bool, false)
    admin_waf_verified        = optional(bool, false)
    r2_lifecycle_verified     = optional(bool, false)
    host_network_verified     = optional(bool, false)
    review_reference          = optional(string, "")
  })
  default  = {}
  nullable = false
}
