# Bind Staging Infrastructure (OpenTofu — T0.4.2)

OpenTofu configuration for Bind's **two-server staging footprint** on OVHcloud US and Cloudflare, grounded in [Section 15 (Reliability and operations)](../../docs/plan/15-reliability-operations.md), [Section 14 (Privacy, security and compliance)](../../docs/plan/14-privacy-security-compliance.md), and [Section 6 (Ingest and storage)](../../docs/plan/06-ingest-storage.md).

> **Safety boundary:** Staging servers, OVHcloud US and Cloudflare accounts, and API credentials are founder-owned dependencies (**T0.4.1**). Never commit `terraform.tfvars`, `backend.hcl`, `.tfstate*`, `.tfplan*`, or credentials.

---

## Scope and ownership

| Layer | Owner | Managed here? |
| --- | --- | --- |
| OVHcloud US account, ordering the two Rise servers, Cloudflare account, domain registration | Founder (**T0.4.1**) | No (read via `data "ovh_dedicated_server"`) |
| vRack private network and server interface attachments | OpenTofu (**T0.4.2**) | **Yes** (`vrack.tf`) |
| OVHcloud Edge Network Firewall on both public IPv4s | OpenTofu (**T0.4.2**) | **Yes** (`firewall.tf`) |
| Cloudflare DNS records (`ingest`, `api`, `app`, `admin`, optional `status`, direct host `A` records) | OpenTofu (**T0.4.2**) | **Yes** (`dns.tf`) |
| Cloudflare TLS/HTTP2/HTTP3 settings, Authenticated Origin Pulls, `admin` WAF allowlist, ingest edge rate limit | OpenTofu (**T0.4.2**) | **Yes** (`cloudflare_security.tf`, toggleable for shared zones) |
| Cloudflare R2 buckets (`segments`, `backups`, `exports`) in the `us` jurisdiction | OpenTofu (**T0.4.2**) | **Yes** (`r2.tf`, importable if created in T0.4.1) |
| Host OS, WireGuard, host `nftables`, LUKS/Clevis/Tang, ClickHouse, Postgres, Envoy, TLS internal CA | Ansible (**T0.4.3**) | No (consumes `tofu output -json ansible_handoff`) |
| Encrypted repo secrets and systemd credentials | Secrets (**T0.4.4**) | No |
| Release build, upload, rolling systemd switch, health watch, rollback | Deploy (**T0.4.5**) | No |
| 7 / 11 / 15-server design-partner, beta, and production HA footprints | OpenTofu (**T11.1**) | No |

---

## Two-server staging topology

Section 15 defines the full production footprints (7 servers for design partners, 11 for private beta, 15 for public launch). Staging collapses that architecture onto **two OVHcloud US Rise servers** connected over a free 1 Gbps **vRack** private network (default `10.42.0.0/24`):

| Server key | Hardware profile | Runs (configured by T0.4.3) | Public ingress | Private vRack IP (default) |
| --- | --- | --- | --- | --- |
| `app` | OVHcloud US Rise-1 (6c/12t, 32 GB, 2x512 GB NVMe, Ubuntu 24.04) | Envoy (TCP 443 TLS + HTTP/2 ALPN + AOP), `gateway`, `api`, `loader`, `worker`, `bind-worker-sandbox`, Postgres 18, staging Prometheus/Grafana/Alertmanager/canary | TCP 443 (Cloudflare proxy) + UDP 51820 (WireGuard from `admin_cidrs`) | `10.42.0.10/24` |
| `data` | OVHcloud US Rise-5 (24c/48t, 128 GB, 2x1.92 TB NVMe) or Rise-1, Ubuntu 24.04 | ClickHouse 26.3 LTS + ClickHouse Keeper (also runs T0.3.8 storage spike, T0.3.9 backup gate, T0.3.12 cold volume gate) | **None on 443**; UDP 51820 (WireGuard from `admin_cidrs`) only | `10.42.0.20/24` |

Traffic flows:
- **Client → Cloudflare → Envoy (`app:443`)**: TLS 1.2+ to Cloudflare, Full (Strict) TLS with Cloudflare Origin CA cert + Authenticated Origin Pulls client cert to Envoy, HTTP/2 ALPN for OTLP/gRPC.
- **`app` ↔ `data`**: Over the vRack private network with TLS from an internal CA (Section 14).
- **Operator / Ansible → `app` & `data`**: Over WireGuard (`UDP/51820`) restricted to `admin_cidrs`. No public SSH once WireGuard bootstrap finishes.
- **Mesh processes → R2**: Direct HTTPS to `https://<account_id>.us.r2.cloudflarestorage.com` over OVHcloud's unmetered egress.

---

## Prerequisites (Founder dependencies — T0.4.1)

Before running `tofu plan` or `tofu apply`:

1. **Tooling & provider lockfile:** Install OpenTofu `>= 1.9.0, < 2.0.0` (required for `encrypted_metadata_alias` and `tofu init -backend=false` early-evaluation behavior with encrypted state).
   - Committed `.terraform.lock.hcl` pins signed provider releases `ovh/ovh` `2.26.0` (signing key `F56D1A6CBDAAADA5`) and `cloudflare/cloudflare` `5.29.0` (signing key `C76001609EE3B136`), verified via `tofu providers lock` for platforms `darwin_arm64`, `darwin_amd64`, `linux_amd64`, and `linux_arm64`.
2. **OVHcloud US account (`us.ovhcloud.com`):**
   - Two Rise servers ordered, delivered, and in state `ok` in the **same US site** (recommended: Vint Hill `vin`; Section 15 notes cross-site vRack between `vin` and `hil` is unverified).
   - Default payment method attached if letting OpenTofu create the free vRack via the order workflow (or create a free vRack in the OVHcloud console and set `existing_vrack_service_name = "pn-..."`).
   - vRack network interface enabled on both servers (confirm `enabled_vrack_vnis` is non-empty).
3. **Cloudflare account:**
   - Domain added as an active zone.
   - R2 enabled on the account.
   - If the three staging R2 buckets were already created in T0.4.1, keep `manage_r2_buckets = true`, import them before `apply`, and audit their lifecycle rules (see [Importing existing T0.4.1 resources](#importing-existing-t041-resources)).
4. **One-time manual Cloudflare dashboard toggle for gRPC:**
   - Section 15 requires gRPC over port 443 with TLS and HTTP/2 ALPN for OTLP/gRPC (`ingest.<staging_domain>`).
   - Cloudflare's OpenAPI specification and `cloudflare/cloudflare` v5 `cloudflare_zone_setting` do **not** expose a `grpc` `setting_id`. Enable **Network → gRPC** once in the Cloudflare dashboard for the staging zone.

---

## Credentials and least-privilege API scopes

All secrets are supplied via environment variables — never in `.tf` or `.tfvars` files.

### 1. OpenTofu state and plan encryption (Section 15)

`versions.tf` enforces PBKDF2 (`sha512`, 600,000 iterations, 32-byte AES-256-GCM key) on both state and plan files (`enforced = true`).

```bash
export TF_VAR_state_encryption_passphrase="$(openssl rand -base64 36)"
```

Store this passphrase in the founder's password manager / encrypted vault (never commit it). Losing the passphrase makes encrypted state unreadable.

### 2. OVHcloud US (`ovh/ovh` `~> 2.26.0`, endpoint `ovh-us`)

```bash
export OVH_APPLICATION_KEY="..."
export OVH_APPLICATION_SECRET="..."
export OVH_CONSUMER_KEY="..."
```

Minimum OVHcloud US API rights for a scoped consumer key:
- `GET /dedicated/server/*` (read server IPs, datacenter, state, and vRack VNIs)
- `GET /vrack/*`, `POST /vrack/*`, `PUT /vrack/*`, `DELETE /vrack/*` (vRack metadata and interface attachments)
- `GET /ip/*`, `POST /ip/*`, `PUT /ip/*`, `DELETE /ip/*` (Edge Network Firewall enablement and rules)
- **Only when `existing_vrack_service_name = null`** (ordering a new free vRack on `ovh-us`):
  - `GET /me`, `GET /me/payment/method*`
  - `GET /order/cart*`, `POST /order/cart*`
  - `GET /me/order/*` (specifically `/me/order/{orderId}/details`, `.../operations`, `.../operations/{operationId}` on `ovh-us`)

### 3. Cloudflare (`cloudflare/cloudflare` `~> 5.29.0`)

```bash
export CLOUDFLARE_API_TOKEN="..."
```

Minimum Cloudflare API Token permissions:
- **Zone → Zone → Read** (zone lookup)
- **Zone → DNS → Edit** (staging DNS records)
- **Zone → Zone Settings → Edit** (when `manage_zone_settings = true`)
- **Zone → SSL and Certificates → Edit** (Authenticated Origin Pulls when `manage_zone_settings = true`)
- **Zone → Zone WAF → Edit** (when `manage_waf_rules = true` or `manage_rate_limit_rules = true`)
- **Account → Workers R2 Storage → Edit** (when `manage_r2_buckets = true`)

---

## Configurable requirements reference

Every operational requirement from Sections 6, 13, 14, and 15 is parameterized in `variables.tf` with input validation. Copy `terraform.tfvars.example` to `terraform.tfvars` (gitignored) and configure the required fields.

### Core environment & OVHcloud

| Variable | Required | Default | Constraints / Notes |
| --- | --- | --- | --- |
| `state_encryption_passphrase` | **Yes** (env) | — | Min 16 chars; pass via `TF_VAR_state_encryption_passphrase` only |
| `environment` | No | `"staging"` | Lowercase alphanumeric + hyphens |
| `ovh_endpoint` | No | `"ovh-us"` | Must be `"ovh-us"` for Bind US-first hosting (§14, §15) |
| `ovh_subsidiary` | No | `"US"` | Locked to `"US"` for OVHcloud US billing |
| `existing_vrack_service_name` | No | `null` | `pn-<digits>` to reuse an existing vRack; `null` orders a new free vRack |
| `vrack_name` | No | `"bind-staging-vrack"` | Display name when OpenTofu creates the vRack |
| `vrack_description` | No | `"Bind staging private network..."` | Description when OpenTofu creates the vRack |
| `vrack_subnet_cidr` | No | `"10.42.0.0/24"` | Valid RFC1918 IPv4 CIDR; both servers' `vrack_private_ipv4` must fall inside it |
| `staging_servers` | **Yes** | — | Exact map keys `"app"` (`ingress_enabled = true`) and `"data"` (`ingress_enabled = false`); see fields below |

Fields on each `staging_servers` entry (`app`, `data`):
- `service_name` *(required)*: OVHcloud dedicated server identifier (e.g., `ns1234567.ip-198-51-100.us`).
- `display_name` *(required)*: Logical host name (`bind-staging-app-1`, `bind-staging-data-1`).
- `role` *(required)*: Role label exported to Ansible (`core-edge-postgres-ops`, `clickhouse-keeper`).
- `hardware_profile` *(optional, default `"rise-1"`)*: Informational profile (`rise-1`, `rise-5`).
- `vrack_private_ipv4` *(required)*: Distinct bare IPv4 address inside `vrack_subnet_cidr` (e.g., `10.42.0.10`, `10.42.0.20`).
- `ingress_enabled` *(required)*: Must be `true` on `app` and `false` on `data`.
- `public_ip_block` *(optional, default `null`)*: Override if the server's primary IPv4 belongs to a routed block larger than `/32`; defaults to `"<server_ip>/32"`.
- `vrack_interface_mode` *(optional, default `"standard"`)*: `"standard"` (`enabled_vrack_vnis[0]`) or `"aggregation"` (`enabled_vrack_aggregation_vnis[0]`).
- `vrack_interface_id` *(optional, default `null`)*: Explicit VNI UUID override if a host exposes multiple vRack interfaces.

### Firewall & admin access (Sections 14 & 15)

| Variable | Required | Default | Constraints / Notes |
| --- | --- | --- | --- |
| `admin_cidrs` | **Yes** | — | 1–7 valid IPv4 CIDRs; `0.0.0.0/0` forbidden. Controls WireGuard ingress AND Cloudflare WAF allowlist for `admin.<staging_domain>` |
| `wireguard_port` | No | `51820` | UDP port opened from `admin_cidrs` on both servers |
| `bootstrap_ssh_cidrs` | No | `[]` | 0–7 IPv4 CIDRs (`0.0.0.0/0` forbidden) for initial T0.4.3 Ansible SSH bootstrap; clear back to `[]` once WireGuard works |
| `allow_external_dns_replies` | No | `true` | Stateless UDP source-port 53 return rule; set `false` if using OVH internal DNS / DoT |
| `allow_external_ntp_replies` | No | `true` | Stateless UDP source-port 123 return rule; set `false` if using OVH internal NTP |
| `allow_icmp` | No | `true` | ICMP permit for PMTUD and diagnostics |
| `edge_firewall_restrict_https_to_cloudflare_ipv4` | No | `false` | See [OVH Edge Network Firewall design](#ovh-edge-network-firewall-design) below |
| `cloudflare_ipv4_cidrs` | No | 15 official ranges | Exported for T0.4.3 host `nftables`; optionally enforced at OVH Edge |
| `cloudflare_ipv6_cidrs` | No | 7 official ranges | Exported for T0.4.3 host `nftables` (OVH Edge Firewall is IPv4-only) |

### Cloudflare DNS, security, and R2 (Sections 6, 13, 14, 15)

| Variable | Required | Default | Constraints / Notes |
| --- | --- | --- | --- |
| `cloudflare_account_id` | **Yes** | — | 32-char lowercase hex Cloudflare account ID |
| `cloudflare_zone_id` | No | `null` | 32-char hex; when `null`, looked up by `domain_name` + `cloudflare_account_id` |
| `domain_name` | **Yes** | — | Apex Cloudflare zone (e.g. `bind.example` or `staging.bind.example`) |
| `env_subdomain` | No | `"staging"` | Prepended to `domain_name`; set `""` when using a dedicated staging zone |
| `app_pages_cname` | No | `null` | Cloudflare Pages target for `app.<staging_domain>`; `null` uses proxied `A` → `app` server |
| `admin_pages_cname` | No | `null` | Cloudflare Pages target for `admin.<staging_domain>`; `null` uses proxied `A` → `app` server |
| `status_page_cname` | No | `null` | Unproxied `CNAME` to external status-page vendor (§15); omitted when `null` |
| `create_host_dns_records` | No | `true` | Creates unproxied `app.hosts.<staging_domain>` and `data.hosts.<staging_domain>` `A` records for WireGuard/Ansible |
| `unproxied_dns_ttl` | No | `300` | TTL (60–86400 s) for unproxied records; proxied records always use `ttl = 1` (Auto) |
| `manage_zone_settings` | No | `true` | TLS 1.2+, Strict SSL, HTTP/2, HTTP/3, AOP. Set `false` if sharing a zone with production |
| `manage_waf_rules` | No | `true` | Zone `http_request_firewall_custom` ruleset (`admin` IP allowlist + `/v1/admin/*` host pin). Set `false` if sharing a zone with production |
| `manage_rate_limit_rules` | No | `true` | Zone `http_ratelimit` ruleset for `/v1/batch` and `/otlp/`. Set `false` if sharing a zone with production |
| `ingest_rate_limit_requests_per_period` | No | `600` | Per-IP per-colo ingest requests allowed per period |
| `ingest_rate_limit_period_seconds` | No | `10` | Must be `10` on Cloudflare Free plan; customizable on Pro+ |
| `ingest_rate_limit_mitigation_timeout_seconds` | No | `10` | Must be `10` on Cloudflare Free plan; customizable on Pro+ |
| `manage_r2_buckets` | No | `true` | Manages `<prefix>-segments`, `<prefix>-backups`, `<prefix>-exports` in `us` jurisdiction |
| `r2_bucket_prefix` | No | `"bind-staging"` | 3–45 lowercase alphanumeric/hyphen chars |
| `r2_location_hint` | No | `"enam"` | `"enam"` (US East / Vint Hill), `"wnam"` (US West / Hillsboro), or `null`; `jurisdiction` is always `"us"` |

---

## R2 jurisdiction and object lifecycle policy

- **`us` jurisdiction is mandatory:** `r2.tf` fixes `jurisdiction = "us"` on all three `cloudflare_r2_bucket` resources (`segments`, `backups`, `exports`) per Sections 6, 14, and 15 ([Cloudflare R2 `us` jurisdiction](https://developers.cloudflare.com/changelog/post/2026-08-17-r2-us-jurisdiction/)).
- **No `cloudflare_r2_bucket_lifecycle` resource in OpenTofu:** Newly created R2 buckets already ship with Cloudflare's documented default 7-day abort rule for incomplete multipart uploads ([R2 object lifecycles](https://developers.cloudflare.com/r2/buckets/object-lifecycles/)), and `cloudflare/cloudflare` `5.29.0` rejects `jurisdiction = "us"` on `cloudflare_r2_bucket_lifecycle` (`default`/`eu`/`fedramp` only).
- **`segments` MUST have no object-expiration rules:** Per Sections 6 and 15, only the loader janitor deletes segment objects 7 days after load completion so unloaded or quarantined segments can never expire prematurely. Because OpenTofu does not manage bucket lifecycle configurations here, this invariant is checked both when importing pre-existing T0.4.1 buckets and as part of staging host acceptance (below).

---

## OVH Edge Network Firewall design

OVHcloud's Edge Network Firewall has three critical platform constraints accounted for in `locals.tf` and `firewall.tf`:

1. **Strict 20-rule cap per IPv4 (`sequence` `0` through `19`):** Sequence `19` is always `DENY ipv4`. OpenTofu preconditions verify that computed rules never exceed 20 and never collide on sequence numbers.
2. **Stateless inbound filtering:** Because OVH does not track connection state, sequence `0` permits `TCP established` return packets, and optional sequences `1`–`3` permit UDP source-port `53` (DNS replies), UDP source-port `123` (NTP replies), and ICMP.
3. **IPv4-only and external-to-OVH only:** It does not filter IPv6 or traffic originating from other OVHcloud tenants. Per Section 14, T0.4.3 **must** also deploy stateful host `nftables` (blocking non-Cloudflare IPv4 & IPv6 on `443` and locking down vRack ports) and Envoy Authenticated Origin Pulls (mTLS).

### Default mode (`edge_firewall_restrict_https_to_cloudflare_ipv4 = false`)

Provides fixed, non-shifting sequence slots so adding/removing temporary `bootstrap_ssh_cidrs` never disrupts active HTTPS or WireGuard sessions:

| Sequence | `app` host | `data` host | Purpose |
| --- | --- | --- | --- |
| `0` | `PERMIT tcp established` | `PERMIT tcp established` | Outbound TCP reply traffic |
| `1` | `PERMIT udp src-port 53` *(opt)* | `PERMIT udp src-port 53` *(opt)* | Outbound DNS replies |
| `2` | `PERMIT udp src-port 123` *(opt)* | `PERMIT udp src-port 123` *(opt)* | Outbound NTP replies |
| `3` | `PERMIT icmp` *(opt)* | `PERMIT icmp` *(opt)* | PMTUD / diagnostics |
| `4` | `PERMIT tcp dst-port 443` | *(omitted)* | HTTPS/gRPC to Envoy (Cloudflare IPs enforced by host `nftables` + AOP mTLS) |
| `5..11` | `PERMIT udp dst-port 51820` (`admin_cidrs`) | `PERMIT udp dst-port 51820` (`admin_cidrs`) | WireGuard admin ingress (up to 7 CIDRs) |
| `12..18` | `PERMIT tcp dst-port 22` (`bootstrap_ssh_cidrs`) | `PERMIT tcp dst-port 22` (`bootstrap_ssh_cidrs`) | Temporary bootstrap SSH (clear to `[]` after T0.4.3) |
| `19` | `DENY ipv4` | `DENY ipv4` | Default deny all remaining inbound IPv4 |

### Strict edge mode (`edge_firewall_restrict_https_to_cloudflare_ipv4 = true`)

Writes all 15 Cloudflare IPv4 CIDRs on `app` sequences `0..14`, `TCP established` at `15`, remaining rules at `16..18`, and `DENY ipv4` at `19`. Because only 3 slots remain (`16..18`), enable this only when using OVH internal DNS/NTP (`allow_external_dns_replies = false`, `allow_external_ntp_replies = false`, `allow_icmp = false`) with 1–3 total WireGuard + bootstrap SSH CIDRs. OpenTofu fails fast during `tofu plan` if the 20-rule limit would be exceeded.

---

## Shared-zone vs dedicated-zone Cloudflare deployment

Cloudflare permits only **one** zone-level entry point ruleset per phase (`http_request_firewall_custom`, `http_ratelimit`).

- **Dedicated staging zone** (recommended, e.g. `domain_name = "staging.bind.example"`, `env_subdomain = ""`): leave `manage_zone_settings = true`, `manage_waf_rules = true`, and `manage_rate_limit_rules = true`.
- **Shared apex zone** (e.g. `domain_name = "bind.example"`, `env_subdomain = "staging"` alongside future production): set `manage_zone_settings = false`, `manage_waf_rules = false`, and `manage_rate_limit_rules = false` in staging once production owns the zone-level settings and rulesets, so the two OpenTofu states never fight over the same zone ruleset.

---

## Optional remote state in R2

By default, OpenTofu writes an **encrypted** local state file (`terraform.tfstate`, gitignored). To share encrypted state via Cloudflare R2:

1. Create a dedicated `us`-jurisdiction R2 bucket for OpenTofu state (separate from `segments`, `backups`, and `exports`).
2. Copy `backend.hcl.example` to `backend.hcl` (gitignored) and fill in `<CLOUDFLARE_ACCOUNT_ID>`.
   - `skip_s3_checksum = true` is required because R2 rejects default AWS SDK CRC32 checksum headers.
   - `use_lockfile = true` requires OpenTofu `>= 1.10.0` (remove that line if running OpenTofu `1.9.x`).
3. Uncomment `backend "s3" {}` in `versions.tf`.
4. Export `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` (scoped R2 S3 API token for the state bucket) and run `tofu init -backend-config=backend.hcl`.

---

## Importing existing T0.4.1 resources

If the founder already created resources manually during T0.4.1, import them before running `tofu apply` so `tofu plan` converges cleanly:

```bash
# 1. Existing R2 buckets created in T0.4.1 (include the `us` jurisdiction suffix!)
tofu import 'cloudflare_r2_bucket.staging["segments"]' '<ACCOUNT_ID>/<PREFIX>-segments/us'
tofu import 'cloudflare_r2_bucket.staging["backups"]'  '<ACCOUNT_ID>/<PREFIX>-backups/us'
tofu import 'cloudflare_r2_bucket.staging["exports"]'  '<ACCOUNT_ID>/<PREFIX>-exports/us'

# 2. Existing vRack (alternative: simply set existing_vrack_service_name = "pn-XXXXXX")
tofu import 'ovh_vrack.staging[0]' 'pn-XXXXXX'

# 3. Existing vRack server interface attachments (if already attached in OVH console)
tofu import 'ovh_vrack_dedicated_server_interface.staging["app"]'  'pn-XXXXXX/<VNI_UUID>'
tofu import 'ovh_vrack_dedicated_server_interface.staging["data"]' 'pn-XXXXXX/<VNI_UUID>'

# 4. Existing zone rulesets (if custom WAF or rate-limit rules already exist in the zone)
tofu import 'cloudflare_ruleset.waf_custom[0]'  'zones/<ZONE_ID>/<RULESET_ID>'
tofu import 'cloudflare_ruleset.rate_limits[0]' 'zones/<ZONE_ID>/<RULESET_ID>'
```

**Mandatory check for imported R2 buckets:** Immediately after importing pre-existing T0.4.1 buckets (because OpenTofu does not reconcile `cloudflare_r2_bucket_lifecycle`), inspect the lifecycle configuration of all three buckets in the `us` jurisdiction via the Cloudflare dashboard or R2 API (`cf-r2-jurisdiction: us`):
- Confirm `<PREFIX>-segments` has **no object-expiration (`deleteObjectsTransition`) rules** (remove any expiration rule before enabling ingest).
- Confirm `<PREFIX>-backups` and `<PREFIX>-exports` still have the default 7-day incomplete multipart upload abort rule (`abortMultipartUploadsTransition`) and no unintended object-expiration rules.

---

## Workflow and T0.4.2 verification check

T0.4.2's completion check is: **`tofu plan` is empty after `tofu apply`.**

```bash
cd infra/staging

# 1. Static validation (works offline / without credentials on OpenTofu >= 1.9.0)
tofu fmt -check -recursive
tofu init -backend=false
tofu validate

# 2. Initialize providers (and optional remote backend) with credentials exported
tofu init
# or: tofu init -backend-config=backend.hcl

# 3. Review the plan (plan file is encrypted at rest via versions.tf)
tofu plan -out=staging.tfplan

# 4. Apply (founder-approved only, after T0.4.1 servers exist)
tofu apply staging.tfplan

# 5. T0.4.2 acceptance check: MUST exit 0 (no changes / empty plan)
tofu plan -detailed-exitcode
```

---

## Handoff to T0.4.3 (Ansible host configuration) and host acceptance

After `tofu apply`, export the structured handoff payload for Ansible:

```bash
tofu output -json ansible_handoff > ../ansible/inventories/staging.tofu.json
```

`ansible_handoff` provides:
- `vrack_service_name` and `vrack_subnet_cidr`
- `hosts.app` and `hosts.data` (`public_ipv4`, `host_fqdn`, `vrack_private_ipv4`, `vrack_prefix`, `role`, `ingress_enabled`)
- `wireguard_port` and `admin_cidrs`
- `cloudflare_ipv4_cidrs` and `cloudflare_ipv6_cidrs` (for stateful host `nftables` allowing only Cloudflare on port 443)
- `r2_us_s3_endpoint` and `r2_buckets` (`segments`, `backups`, `exports`)
- `public_hostnames` (`ingest`, `api`, `app`, `admin`, `status`)

**Host acceptance check for R2 `segments` lifecycle safety:** Before declaring staging ready for ingest, host acceptance MUST verify that `<prefix>-segments` exists in the `us` jurisdiction and has **no object-expiration (`deleteObjectsTransition`) lifecycle rules** enabled (fail acceptance if any object-expiration rule is found):

```bash
# Read-only check against the Cloudflare R2 lifecycle API (requires Account R2 Read token)
curl -fsS \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  -H "cf-r2-jurisdiction: us" \
  "https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID}/r2/buckets/${R2_SEGMENTS_BUCKET}/lifecycle" \
  | jq -e '
      .success == true and
      ([(.result.rules // [])[] | select(.enabled != false and .deleteObjectsTransition != null)] | length == 0)
    '
```

Once T0.4.3 confirms WireGuard admin access works on both `app` and `data`, remove any temporary `bootstrap_ssh_cidrs` entry (set back to `[]`) and re-run `tofu apply` + `tofu plan -detailed-exitcode`.
