# -----------------------------------------------------------------------------
# State Encryption (Section 15)
# -----------------------------------------------------------------------------

variable "state_encryption_passphrase" {
  description = "Passphrase for OpenTofu PBKDF2 + AES-GCM state and plan encryption (minimum 16 characters). Supply via TF_VAR_state_encryption_passphrase; never commit to git."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_encryption_passphrase) >= 16
    error_message = "state_encryption_passphrase must be at least 16 characters long."
  }
}

# -----------------------------------------------------------------------------
# Environment & OVHcloud US Configuration (Section 15)
# -----------------------------------------------------------------------------

variable "environment" {
  description = "Logical environment identifier used in naming, tags, and descriptions."
  type        = string
  default     = "staging"

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.environment))
    error_message = "environment must contain only lowercase letters, numbers, and hyphens."
  }
}

variable "ovh_endpoint" {
  description = "OVHcloud API endpoint. Bind is US-first (Section 14 & 15) and uses ovh-us (https://api.us.ovhcloud.com/1.0)."
  type        = string
  default     = "ovh-us"

  validation {
    condition     = contains(["ovh-us", "ovh-eu", "ovh-ca"], var.ovh_endpoint)
    error_message = "ovh_endpoint must be one of: ovh-us, ovh-eu, ovh-ca."
  }
}

variable "ovh_subsidiary" {
  description = "OVHcloud billing subsidiary used when ordering a free vRack. Must be US for OVHcloud US accounts."
  type        = string
  default     = "US"

  validation {
    condition     = var.ovh_subsidiary == "US"
    error_message = "ovh_subsidiary must be \"US\" for OVHcloud US staging."
  }
}

variable "existing_vrack_service_name" {
  description = "Existing OVHcloud vRack service name (e.g. pn-123456). When null, OpenTofu provisions a new free vRack via OVHcloud's order workflow."
  type        = string
  default     = null

  validation {
    condition     = var.existing_vrack_service_name == null || can(regex("^pn-[0-9]+$", var.existing_vrack_service_name))
    error_message = "existing_vrack_service_name must be null or match ^pn-[0-9]+$."
  }
}

variable "vrack_name" {
  description = "Display name for the OVHcloud vRack when created by OpenTofu."
  type        = string
  default     = "bind-staging-vrack"
}

variable "vrack_description" {
  description = "Description for the OVHcloud vRack when created by OpenTofu."
  type        = string
  default     = "Bind staging private network connecting app and data Rise servers"
}

variable "vrack_subnet_cidr" {
  description = "Private RFC1918 IPv4 CIDR used on the vRack interface between staging servers (consumed by Ansible in T0.4.3)."
  type        = string
  default     = "10.42.0.0/24"

  validation {
    condition = (
      can(cidrhost(var.vrack_subnet_cidr, 0)) &&
      can(regex("^(10\\.|172\\.(1[6-9]|2[0-9]|3[0-1])\\.|192\\.168\\.)[0-9./]+$", var.vrack_subnet_cidr))
    )
    error_message = "vrack_subnet_cidr must be a valid RFC1918 IPv4 CIDR block."
  }
}

# -----------------------------------------------------------------------------
# Two-Server Staging Footprint (Section 15 & T0.4.1 / T0.4.2)
# -----------------------------------------------------------------------------

variable "staging_servers" {
  description = <<-EOT
    The two founder-ordered OVHcloud US Rise dedicated servers for staging (keys MUST be "app" and "data"):
      - "app":  Envoy (443 TLS/HTTP2/gRPC + AOP), gateway, api, loader, worker, Postgres 18, staging ops/canary.
      - "data": ClickHouse 26.3 LTS + Keeper (no public 443 ingress; reachable over vRack TLS and WireGuard admin).
  EOT
  type = map(object({
    service_name         = string
    display_name         = string
    role                 = string
    hardware_profile     = optional(string, "rise-1")
    vrack_private_ipv4   = string
    ingress_enabled      = bool
    public_ip_block      = optional(string, null)
    vrack_interface_mode = optional(string, "standard")
    vrack_interface_id   = optional(string, null)
  }))

  validation {
    condition = (
      length(var.staging_servers) == 2 &&
      contains(keys(var.staging_servers), "app") &&
      contains(keys(var.staging_servers), "data")
    )
    error_message = "staging_servers must define exactly two servers keyed as \"app\" and \"data\"."
  }

  validation {
    condition     = var.staging_servers["app"].ingress_enabled == true && var.staging_servers["data"].ingress_enabled == false
    error_message = "In the two-server staging topology, \"app\" must have ingress_enabled = true and \"data\" must have ingress_enabled = false."
  }

  validation {
    condition = (
      length(distinct([for s in values(var.staging_servers) : s.service_name])) == 2 &&
      alltrue([for s in values(var.staging_servers) : length(trimspace(s.service_name)) > 0])
    )
    error_message = "Each server in staging_servers must have a distinct, non-empty OVHcloud service_name."
  }

  validation {
    condition = (
      length(distinct([for s in values(var.staging_servers) : s.vrack_private_ipv4])) == 2 &&
      alltrue([
        for s in values(var.staging_servers) :
        can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}$", s.vrack_private_ipv4)) &&
        can(cidrhost("${s.vrack_private_ipv4}/32", 0))
      ])
    )
    error_message = "Each server must define a distinct, valid bare IPv4 address for vrack_private_ipv4 (without /prefix)."
  }

  validation {
    condition = alltrue([
      for s in values(var.staging_servers) :
      contains(["standard", "aggregation"], s.vrack_interface_mode)
    ])
    error_message = "vrack_interface_mode must be either \"standard\" or \"aggregation\"."
  }

  validation {
    condition = alltrue([
      for s in values(var.staging_servers) :
      s.public_ip_block == null || (
        can(cidrhost(s.public_ip_block, 0)) &&
        can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$", s.public_ip_block))
      )
    ])
    error_message = "public_ip_block, when provided, must be a valid IPv4 CIDR block (for example 198.51.100.10/32)."
  }
}

# -----------------------------------------------------------------------------
# Network Access & OVH Edge Network Firewall (Sections 14 & 15)
# -----------------------------------------------------------------------------

variable "admin_cidrs" {
  description = "Founder fixed IPv4 CIDR blocks permitted to reach WireGuard on staging hosts and admin.<staging_domain> through Cloudflare WAF (1 to 7 CIDRs; 0.0.0.0/0 is forbidden)."
  type        = list(string)

  validation {
    condition     = length(var.admin_cidrs) >= 1 && length(var.admin_cidrs) <= 7
    error_message = "admin_cidrs must contain between 1 and 7 IPv4 CIDR entries (OVH Edge Firewall slot budget)."
  }

  validation {
    condition = alltrue([
      for cidr in var.admin_cidrs :
      can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$", trimspace(cidr))) &&
      can(cidrhost(trimspace(cidr), 0)) &&
      trimspace(cidr) != "0.0.0.0/0"
    ])
    error_message = "Every admin_cidrs entry must be a valid IPv4 CIDR block and must not be 0.0.0.0/0."
  }
}

variable "wireguard_port" {
  description = "UDP port for WireGuard admin access on staging hosts (configured by Ansible in T0.4.3)."
  type        = number
  default     = 51820

  validation {
    condition     = var.wireguard_port >= 1 && var.wireguard_port <= 65535
    error_message = "wireguard_port must be between 1 and 65535."
  }
}

variable "bootstrap_ssh_cidrs" {
  description = "Optional temporary IPv4 CIDR blocks allowed to reach TCP/22 during initial T0.4.3 host bootstrap. Set to [] as soon as WireGuard admin access is verified."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.bootstrap_ssh_cidrs) <= 7
    error_message = "bootstrap_ssh_cidrs may contain at most 7 IPv4 CIDR entries."
  }

  validation {
    condition = alltrue([
      for cidr in var.bootstrap_ssh_cidrs :
      can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$", trimspace(cidr))) &&
      can(cidrhost(trimspace(cidr), 0)) &&
      trimspace(cidr) != "0.0.0.0/0"
    ])
    error_message = "Every bootstrap_ssh_cidrs entry must be a valid IPv4 CIDR block and must not be 0.0.0.0/0."
  }
}

variable "allow_external_dns_replies" {
  description = "Permit stateless UDP source-port 53 return packets through the OVH Edge Network Firewall. Set false if hosts exclusively query OVH internal resolvers or DNS-over-TLS."
  type        = bool
  default     = true
}

variable "allow_external_ntp_replies" {
  description = "Permit stateless UDP source-port 123 return packets through the OVH Edge Network Firewall. Set false if hosts exclusively sync with OVH internal NTP."
  type        = bool
  default     = true
}

variable "allow_icmp" {
  description = "Permit ICMP through the OVH Edge Network Firewall for Path MTU discovery and reachability diagnostics."
  type        = bool
  default     = true
}

variable "edge_firewall_restrict_https_to_cloudflare_ipv4" {
  description = <<-EOT
    When false (default), the OVH Edge Network Firewall opens TCP/443 on ingress hosts while host nftables (T0.4.3)
    restricts TCP/443 to Cloudflare IPv4+IPv6 ranges and Envoy enforces Cloudflare Authenticated Origin Pulls (Section 14).
    When true, all 15 Cloudflare IPv4 CIDRs are written directly to the OVH Edge Network Firewall (consuming 15 of the 20
    rule slots per IP; requires reducing DNS/NTP/ICMP/admin/bootstrap rules so total non-deny rules <= 19).
  EOT
  type    = bool
  default = false
}

variable "cloudflare_ipv4_cidrs" {
  description = "Cloudflare published IPv4 edge proxy ranges (https://www.cloudflare.com/ips-v4/). Exported for T0.4.3 host nftables and optionally enforced at OVH Edge Firewall."
  type        = list(string)
  default = [
    "173.245.48.0/20",
    "103.21.244.0/22",
    "103.22.200.0/22",
    "103.31.4.0/22",
    "141.101.64.0/18",
    "108.162.192.0/18",
    "190.93.240.0/20",
    "188.114.96.0/20",
    "197.234.240.0/22",
    "198.41.128.0/17",
    "162.158.0.0/15",
    "104.16.0.0/13",
    "104.24.0.0/14",
    "172.64.0.0/13",
    "131.0.72.0/22",
  ]

  validation {
    condition     = length(var.cloudflare_ipv4_cidrs) >= 1 && length(var.cloudflare_ipv4_cidrs) <= 15
    error_message = "cloudflare_ipv4_cidrs must contain between 1 and 15 IPv4 CIDRs."
  }

  validation {
    condition = alltrue([
      for cidr in var.cloudflare_ipv4_cidrs :
      can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$", trimspace(cidr))) &&
      can(cidrhost(trimspace(cidr), 0))
    ])
    error_message = "Every cloudflare_ipv4_cidrs entry must be a valid IPv4 CIDR block."
  }
}

variable "cloudflare_ipv6_cidrs" {
  description = "Cloudflare published IPv6 edge proxy ranges (https://www.cloudflare.com/ips-v6/). Exported for T0.4.3 host nftables because OVH Edge Firewall filters IPv4 only."
  type        = list(string)
  default = [
    "2400:cb00::/32",
    "2606:4700::/32",
    "2803:f800::/32",
    "2405:b500::/32",
    "2405:8100::/32",
    "2a06:98c0::/29",
    "2c0f:f248::/32",
  ]

  validation {
    condition     = length(var.cloudflare_ipv6_cidrs) >= 1 && alltrue([for cidr in var.cloudflare_ipv6_cidrs : can(cidrhost(trimspace(cidr), 0))])
    error_message = "Every cloudflare_ipv6_cidrs entry must be a valid IPv6 CIDR block."
  }
}

# -----------------------------------------------------------------------------
# Cloudflare DNS, TLS, WAF, Rate Limits, and R2 (Sections 6, 13, 14, 15)
# -----------------------------------------------------------------------------

variable "cloudflare_account_id" {
  description = "Cloudflare Account ID (32-character hexadecimal string)."
  type        = string

  validation {
    condition     = can(regex("^[a-f0-9]{32}$", var.cloudflare_account_id))
    error_message = "cloudflare_account_id must be a 32-character lowercase hexadecimal string."
  }
}

variable "cloudflare_zone_id" {
  description = "Optional Cloudflare Zone ID (32-character hex). When null, OpenTofu resolves the zone from domain_name and cloudflare_account_id."
  type        = string
  default     = null

  validation {
    condition     = var.cloudflare_zone_id == null || can(regex("^[a-f0-9]{32}$", var.cloudflare_zone_id))
    error_message = "cloudflare_zone_id must be null or a 32-character lowercase hexadecimal string."
  }
}

variable "domain_name" {
  description = "Cloudflare DNS zone apex domain (for example bind.example or staging.bind.example)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.domain_name))
    error_message = "domain_name must be a valid lowercase DNS domain name without trailing dot."
  }
}

variable "env_subdomain" {
  description = "Subdomain segment prepended to domain_name for staging hostnames (e.g. \"staging\" yields ingest.staging.<domain>). Set to \"\" when domain_name is already a dedicated staging zone."
  type        = string
  default     = "staging"

  validation {
    condition     = var.env_subdomain == "" || can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", var.env_subdomain))
    error_message = "env_subdomain must be empty or a valid lowercase DNS label."
  }
}

variable "app_pages_cname" {
  description = "Optional Cloudflare Pages hostname (e.g. bind-staging-app.pages.dev) for app.<staging_domain>. When null, creates a proxied A record pointing to the staging app host."
  type        = string
  default     = null
}

variable "admin_pages_cname" {
  description = "Optional Cloudflare Pages hostname (e.g. bind-staging-admin.pages.dev) for admin.<staging_domain>. When null, creates a proxied A record pointing to the staging app host."
  type        = string
  default     = null
}

variable "status_page_cname" {
  description = "Optional external status-page vendor target hostname for status.<staging_domain> (created unproxied per Section 15). Leave null until the external monitoring vendor is chosen."
  type        = string
  default     = null
}

variable "create_host_dns_records" {
  description = "Create unproxied DNS A records (app.hosts.<staging_domain>, data.hosts.<staging_domain>) for direct WireGuard peer endpoints and Ansible inventory."
  type        = bool
  default     = true
}

variable "unproxied_dns_ttl" {
  description = "TTL in seconds for unproxied DNS records (status CNAME and host A records). Proxied records always use automatic TTL (1)."
  type        = number
  default     = 300

  validation {
    condition     = var.unproxied_dns_ttl >= 60 && var.unproxied_dns_ttl <= 86400
    error_message = "unproxied_dns_ttl must be between 60 and 86400 seconds."
  }
}

variable "manage_zone_settings" {
  description = "Manage zone-wide TLS, HTTP/2, HTTP/3, and Authenticated Origin Pulls settings. Set false if staging shares a Cloudflare zone owned by production."
  type        = bool
  default     = true
}

variable "manage_waf_rules" {
  description = "Manage the zone http_request_firewall_custom ruleset (restricts admin.<staging_domain> to admin_cidrs and blocks /v1/admin/* on other hostnames per Section 14). Set false if sharing a zone owned by production."
  type        = bool
  default     = true
}

variable "manage_rate_limit_rules" {
  description = "Manage the zone http_ratelimit ruleset protecting ingest endpoints (/v1/batch and /otlp/) per Section 14. Set false if sharing a zone owned by production."
  type        = bool
  default     = true
}

variable "ingest_rate_limit_requests_per_period" {
  description = "Maximum ingest requests per IP per Cloudflare colo per rate-limit period before edge 429/block."
  type        = number
  default     = 600

  validation {
    condition     = var.ingest_rate_limit_requests_per_period >= 10
    error_message = "ingest_rate_limit_requests_per_period must be at least 10."
  }
}

variable "ingest_rate_limit_period_seconds" {
  description = "Cloudflare rate-limit counting window in seconds (must be 10 on Cloudflare Free plan; 10/60/etc. on Pro+)."
  type        = number
  default     = 10

  validation {
    condition     = var.ingest_rate_limit_period_seconds >= 10
    error_message = "ingest_rate_limit_period_seconds must be at least 10."
  }
}

variable "ingest_rate_limit_mitigation_timeout_seconds" {
  description = "Cloudflare rate-limit mitigation timeout in seconds (must be 10 on Cloudflare Free plan)."
  type        = number
  default     = 10

  validation {
    condition     = var.ingest_rate_limit_mitigation_timeout_seconds >= 10
    error_message = "ingest_rate_limit_mitigation_timeout_seconds must be at least 10."
  }
}

variable "manage_r2_buckets" {
  description = "Manage the three staging R2 buckets (segments, backups, exports) in the us jurisdiction. Keep true and import buckets if created manually during T0.4.1."
  type        = bool
  default     = true
}

variable "r2_bucket_prefix" {
  description = "Name prefix for the three staging R2 buckets (<prefix>-segments, <prefix>-backups, <prefix>-exports)."
  type        = string
  default     = "bind-staging"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,43}[a-z0-9]$", var.r2_bucket_prefix))
    error_message = "r2_bucket_prefix must be 3 to 45 lowercase alphanumeric/hyphen characters."
  }
}

variable "r2_location_hint" {
  description = "Optional best-effort R2 location hint (\"enam\" for US East near Vint Hill VA, \"wnam\" for US West near Hillsboro OR, or null). The guaranteed jurisdiction is always fixed to \"us\" per Section 14."
  type        = string
  default     = "enam"

  validation {
    condition     = var.r2_location_hint == null || contains(["enam", "wnam"], var.r2_location_hint)
    error_message = "r2_location_hint must be null, \"enam\", or \"wnam\"."
  }
}

variable "r2_abort_incomplete_multipart_days" {
  description = "Days after which incomplete multipart uploads are aborted on the backups and exports buckets. The segments bucket intentionally has NO lifecycle rule (Sections 6 and 15)."
  type        = number
  default     = 7

  validation {
    condition     = var.r2_abort_incomplete_multipart_days >= 1 && var.r2_abort_incomplete_multipart_days <= 30
    error_message = "r2_abort_incomplete_multipart_days must be between 1 and 30 days."
  }
}
