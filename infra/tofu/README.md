# Bind staging infrastructure (T0.4.2)

One OpenTofu root for staging only. This is the two-server starting footprint
from [E0.4](../../docs/plan/21-task-breakdown.md), not the design-partner or
production topology in [section 15](../../docs/plan/15-reliability-operations.md).
D5a selects OVHcloud US; D21 keeps TLS termination in Mesh.

| Server key | Initial placement | Public name | Private address (example) |
| --- | --- | --- | --- |
| `gateway` | Mesh gateway and loader | `ingest-staging.<zone>` | `10.42.0.10/24` |
| `api` | Mesh API, worker, Postgres and ClickHouse | `api-staging.<zone>` | `10.42.0.11/24` |

Choose two Rise servers at the **same US site** (Vint Hill, VA or Hillsboro, OR);
no HA or cross-region failover is claimed. Each public origin is an independent
Mesh process listening on 443 with TLS (`HTTP.serve_tls`). Cloudflare is the
public edge; its two orange-cloud A records point to the two actual OVH main
IPv4 addresses. There is no Envoy, origin proxy, tunnel relay, extra machine or
paid load balancer in this root. There is no public DNS for private addresses,
database listeners, SSH, metrics or health listeners. DNS uses single-level
staging names so a normally covered Cloudflare wildcard certificate can serve
them; verify actual edge certificate coverage before publishing.

The founder orders the servers in T0.4.1. Tofu reads them rather than managing
their purchase, termination or OS installation. One isolated vRack may be
created from an explicitly confirmed catalog plan or reused by supplying its
actual service name. The two server/interface attachments are managed by Tofu.
The host IPv4 assignments and stateful firewall rules are **declarations**,
exported for T0.4.3; this root does not log into hosts or otherwise apply them.
The three staging R2 buckets are managed here; import any buckets already
created by the founder. TLS certificates, WireGuard peers/keys, disk encryption,
software installation, deploys and secret delivery are separate tasks. Edge
WAF/rate rules, R2 lifecycle policies and any OVH edge firewall remain externally
owned, but their verification is required before DNS publication.

## Provider contracts

Pinned providers, both listed in the OpenTofu registry:

- [ovh/ovh 2.26.0](https://registry.opentofu.org/v1/providers/ovh/ovh/versions) — the version in section 15 and [US hosting research](../../.audit/research/us-hosting.md).
  The tagged [provider authentication](https://github.com/ovh/terraform-provider-ovh/blob/v2.26.0/docs/index.md),
  [dedicated server data source](https://github.com/ovh/terraform-provider-ovh/blob/v2.26.0/docs/data-sources/dedicated_server.md),
  [vRack resource](https://github.com/ovh/terraform-provider-ovh/blob/v2.26.0/docs/resources/vrack.md),
  [existing vRack schema](https://github.com/ovh/terraform-provider-ovh/blob/v2.26.0/ovh/data_vrack_gen.go),
  [legacy attachment](https://github.com/ovh/terraform-provider-ovh/blob/v2.26.0/docs/resources/vrack_dedicated_server.md)
  and [VNI attachment](https://github.com/ovh/terraform-provider-ovh/blob/v2.26.0/docs/resources/vrack_dedicated_server_interface.md)
  establish the respective argument and attribute names. `ovh-us` is explicit, not the European API.
- [cloudflare/cloudflare 5.29.0](https://registry.opentofu.org/v1/providers/cloudflare/cloudflare/versions)
  — selected and pinned here because the plan does not specify a Cloudflare
  provider version. See the tagged [DNS record schema](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v5.29.0/docs/resources/dns_record.md),
  [zone data source](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v5.29.0/docs/data-sources/zone.md),
  [zone-setting schema](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v5.29.0/docs/data-sources/zone_setting.md)
  [IP ranges data source](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v5.29.0/docs/data-sources/ip_ranges.md)
  and [R2 bucket schema](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v5.29.0/docs/resources/r2_bucket.md).
  Uses v5's `cloudflare_dns_record` with `content`, not the legacy v4 record resource.

The committed lock file is recovered from the verified historical
`e4e36c8:infra/staging/.terraform.lock.hcl`: provider addresses, selected
versions and every package hash are unchanged. Only its two descriptive
`constraints` entries are narrowed from `~>` to exact versions to match this
root. Initialize using `-lockfile=readonly`; review any intentional future
provider changes separately.

OpenTofu ≥1.9 and <2.0 is required. State and saved plans use enforced
[OpenTofu encryption](https://opentofu.org/docs/language/state/encryption/) with
AES-GCM and an out-of-band PBKDF2 passphrase. The local backend intentionally
does not assume an account, bucket or state service exists.

These schemas were reviewed from published provider source/docs at the pinned
tags. The US account's actual vRack catalog, API availability, the delivered
server/VNI values and the domain's settings still need verification by the
founder. No provider was installed or live API operation performed as part of
this implementation.

## Host firewall and private network contract

The `nftables_by_host` output renders one IPv4/IPv6 `inet` table per server.
The baseline is default-deny incoming and forwarded traffic, egress allowed.
It admits loopback, established/related traffic and ICMP/ICMPv6 needed for
network operation. New inbound connections:

| Interface | Source | Destination |
| --- | --- | --- |
| Public NIC | [Cloudflare's current IPv4 and IPv6 ranges](https://www.cloudflare.com/ips/) | TCP 443 only |
| Public NIC | Founder-approved narrow admin IPv4 CIDRs | UDP 51820 (WireGuard only) |
| WireGuard | Authenticated VPN peers | TCP 22 (SSH only) |
| vRack NIC | Other staging machine's exact private IPv4 | This machine's private IPv4, explicitly configured peer TCP ports only |

The example allows Postgres TLS (5432) and ClickHouse HTTPS (8443) on the API/data
host, only from the gateway/loader peer, and peer-only Tang (7500) on both
hosts for encrypted-volume unlock. Remote metrics scraping remains optional:
add only the selected private destination ports (node exporter 9100,
ClickHouse metrics 9363 on the API host) if the other staging host is the
approved scraper. Add private listener ports only as needed, never on public ingress. Private IPv4 is assigned
on the vRack NIC with the specified /24 and **no default gateway**. Verify that
this subnet does not overlap with WireGuard, OVH or other local routes. Bind
database services and private metrics/readiness listeners to private addresses;
use internal CA TLS as in [section 14](../../docs/plan/14-privacy-security-compliance.md).
Use WireGuard's authenticated peers and exact AllowedIPs; do not run a public
SSH service. No plaintext public HTTP listener, database port, metrics port or
gRPC-specific port is opened.

Cloudflare CIDRs come from its provider data source, are checked for nonempty
IPv4 and IPv6 lists, and are rendered deterministically. A refresh changing
these ranges is an infrastructure change: review and deploy the new host
firewall through T0.4.3's configuration tooling. IP allowlisting is not origin
identity authentication; authenticated origin pulls wait for M27 (Mesh client
certificate verification). Require valid hostname-matching origin certificates
and strict origin TLS throughout. OTLP/gRPC waits for M28.

The private vRack attachment and the interface-scoped host rules form the
network boundary. The rules do not pretend to be an OVH edge firewall:
`ovh_ip_firewall*` operates on IPv4 addresses, and applicability/coverage on
these US Rise primary addresses is not established. The host firewall is
required even if the founder later enables a separate OVH edge ACL. Nothing
in this root claims an applied host firewall or a verified network policy yet.

**OVH edge firewall audit (both public IPs):** establish whether Edge Network
Firewall is available and enabled, including any rule set that activates only
during mitigation. Record the actual coverage, rule order, priorities and any
legacy ACLs in the operator review. Check that the edge policy allows approved
WireGuard handshakes, Cloudflare TLS to **both** origins, return traffic for
outbound HTTPS/DNS/NTP and required ICMP. In particular, an older data-host
policy can block all incoming TCP 443; do not assume it matches the new API
role. OVH filtering is not a stateful host firewall, and does not replace the
IPv6 and private-interface checks. If edge policy is unavailable, record that
fact and verify the host firewall remains the effective boundary. Any change
to a live edge ACL needs separate founder approval. Do not mark
`host_network_verified` until this audit and T0.4.3 checks are complete.

## R2 jurisdiction and lifecycle contract

This root always manages `<prefix>-segments`, `<prefix>-backups` and
`<prefix>-exports` in the explicitly configured Cloudflare account.
`jurisdiction = "us"` is mandatory; a location hint alone does not establish
residency. Choose the existing staging prefix when adopting T0.4.1 buckets
and use the resulting `r2` output's HTTPS endpoint with that jurisdiction.
Do not create substitute buckets or try to change an existing bucket's
jurisdiction. Access tokens and bucket-specific application permissions
belong to T0.4.4, not this configuration.

Only the loader janitor may delete a segment, seven days **after its load unit
is done** (section 6). No object-expiration rule is allowed on `segments`,
including a date, an age, a prefix-specific or a disabled expiration rule.
The pinned provider [lifecycle resource validator](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v5.29.0/internal/services/r2_bucket_lifecycle/schema.go)
excludes `us`, so this root deliberately does not declare a
`cloudflare_r2_bucket_lifecycle` resource and never uses default jurisdiction
as a workaround. [New R2 buckets](https://developers.cloudflare.com/r2/buckets/object-lifecycles/)
already have a seven-day incomplete multipart upload abort rule; that rule
does not delete completed objects. Backups must retain their required chains,
and exports must honor their retention commitments; no age-based expiration
or unreviewed storage transition is part of this initial staging policy.

**External acceptance, not a Tofu drift check:** after importing or creating
the buckets, before starting ingest (including pre-DNS health/acceptance),
before publishing DNS, and after any lifecycle change, the owner must inspect
the identity, jurisdiction and lifecycle of all three buckets. Use the
Cloudflare dashboard or the read-only
[lifecycle GET API](https://developers.cloudflare.com/api/resources/r2/subresources/buckets/subresources/lifecycle/methods/get/)
with the actual account and each actual bucket name, sending the
`cf-r2-jurisdiction: us` header. Verify that the bucket identity itself is
US-jurisdiction; the lifecycle response alone does not establish identity.
With authorized read access, save the successful responses outside the repo
in a protected temporary directory (never include authorization headers).
The credential-free local acceptance checker can verify these saved responses:

```sh
python3 -B tests/check_r2_lifecycle.py \
  --segments '<segments-response.json>' \
  --backups '<backups-response.json>' \
  --exports '<exports-response.json>'
```

Replace the documentation placeholders with actual local file paths. It
fails on missing/malformed rule arrays, object expiration, unexpected storage
or multipart transitions, and missing default seven-day incomplete upload
cleanup in backups or exports. On segments either no rules or just the
standard incomplete multipart cleanup is acceptable. A failed or unavailable
read is not a pass. If a prior expiration policy existed, stop and have the
owner correct it and verify no pending expiration of already-written
segments before ingest; do not automatically delete or alter rules here.
Record timestamped redacted evidence and recheck before enabling DNS; only
then set `publication_verification.r2_lifecycle_verified = true`.

## Founder-only setup and reviewed change procedure

**Do not run a real plan or apply until T0.4.1 is ready and the founder has
authorized the operation.** Only use a staging state and staging services.
No credentials, purchase decisions, vRack IDs, interface IDs or DNS IDs are
invented here.

1. Confirm the actual two dedicated OVH US subscriptions and same-site
   datacenter code, capacity, `state = "ok"`, distinct numeric server IDs,
   distinct main IPv4s and vRack capability. The founder decides and approves
   any purchase. Use an empty or dedicated staging-only vRack, not a
   production/shared vRack; check that neither server/NIC belongs to another
   vRack. If selecting an existing vRack, enter its real service name. If
   creating one, first confirm a free US offer and its actual plan code,
   duration, pricing mode, and any payment requirement. Even free vRack
   creation uses OVH's order workflow. Do not create order carts in planning.
   The attachment precondition checks that the selected configurable VNI is
   unbound or already bound to the resolved staging vRack, not a foreign one.
   Legacy attachment membership is an external check. A new vRack's name
   may be unknown until creation, so for that path verify both selected VNIs
   are unbound **before approving the order**; a deferred precondition must
   not be treated as evidence. Prefer the existing-vRack path if already
   attached. On later plans a still-managed vRack's own service name is valid.
2. Copy `staging.tfvars.example` to `staging.tfvars`. Replace **all**
   placeholders, including the TEST-NET admin address, example domain,
   service names, and actual Linux public/private NIC names. If the server
   exposes configurable network interfaces, set `vrack_interface_id` to its
   actual enabled vRack/aggregation VNI UUID, not a Linux interface name or
   public VNI. Otherwise omit the UUID to use the legacy server attachment.
   Supply the actual Cloudflare account ID and staging bucket prefix.
   Leave `publish_dns = false` and all verification flags false initially,
   unless adopting already-published canonical DNS (see adoption below).
3. Use founder-controlled scoped provisioning credentials, injected from a
   secure store into the operator process: `OVH_ACCESS_TOKEN` (short-lived
   scoped access token) or `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`
   and `OVH_CONSUMER_KEY` for OVH; `CLOUDFLARE_API_TOKEN` for Cloudflare.
   OVH needs access to read the two servers (including IPs/VNIs), read the
   selected vRack and manage its two attachments; order permissions are
   needed only when explicitly creating a vRack. Cloudflare needs the intended
   zone's DNS read/write and zone/zone-settings read permissions, plus
   account-scoped Workers R2 Storage Write for managing the staging buckets.
   Use a separate authorized read-only verification path for lifecycle, WAF and
   rate rule inspection. Do not use broad production credentials or a global
   API key.
4. Generate a unique, high-entropy state encryption passphrase (at least 32
   characters) and securely inject it as `TF_VAR_state_passphrase` for the
   whole operation. Do not write it, tokens or other secrets in tfvars, CLI
   arguments, terminal history or the repo. Store an encrypted state backup
   and recoverable key separately. Use one operator and a protected,
   non-shared working directory; local state has no distributed locking.
   Do not override encryption with `TF_ENCRYPTION` or blindly reuse old state.
   Avoid TF_LOG/debug logging and do not publish state, saved plans or
   unredacted outputs. The historical lock is already present; use it
   read-only, never initialize with `-upgrade` to get around checksum errors.

From `infra/tofu/`, initialize and validate the configuration before imports or
planning:

```sh
umask 077
tofu init -input=false -lockfile=readonly
tofu fmt -check -recursive
tofu validate
```

### Adoption of existing resources and historical state

Before the first plan, inspect OVH and Cloudflare for resources already present.
If there is **any** previous staging state (notably the historical
`infra/staging/` project at `e4e36c8`), stop before imports or plans. This
root is not a drop-in replacement for that state. Historical roles were
`app` and `data`, and historical records, edge ACLs and zone rulesets have
different addresses/semantics. The old backend may be remote. Freeze old
automation and have the founder inventory the encrypted state in a protected
operator workspace with its original backend, config and key. Back it up
separately and verify recovery. There must be one state owner per object;
do not import resources into a second state while another active state
still owns them, and never apply a plan that removes old addresses by
destroying their resources.

The encryption key provider preserves the historical
`encrypted_metadata_alias = "bind_staging_pbkdf2_v1"`, PBKDF2 SHA-512,
600,000 iterations, 32-byte key and salt, and AES-GCM with the same enforced
state/plan encryption. The current input name is `TF_VAR_state_passphrase`;
the historical name was `TF_VAR_state_encryption_passphrase`. This alias
preserves metadata compatibility with the old key, not resource or backend
compatibility. If the historical key is shorter than the new 32-character
minimum, rekey using the old root and a separately reviewed encrypted
migration before adoption. If an old state uses another alias or key, recover
it with its own configuration first. Do not disable encryption, expose
plaintext state or reuse old saved plans.

Prepare a reviewed migration/ownership manifest mapping each existing live
object (actual ID, role and desired state) to its new address, or to an
external owner. For example, the same R2 buckets keep
`cloudflare_r2_bucket.staging["segments"]` (and `backups`, `exports`).
Do not infer a server-role mapping from an old key alone. Transfer the existing
state entries to the canonical root with an approved state migration, or
retire old state ownership without deleting resources and import under the
new addresses. The founder must approve the migration separately. Preserve
existing edge firewall and zone ruleset ownership outside this root. These
resources are not managed here and must not be destroyed because they're
absent from the new configuration.

Inventory every existing DNS record, including old
`ingest.staging.<zone>`, `api.staging.<zone>`, `app`, `admin`, status and
direct host records (or equivalent names in a dedicated zone). Confirm
traffic, TLS, edge policies and ongoing ownership or a reviewed cutover for
each. The canonical names are `ingest-staging.<zone>` and
`api-staging.<zone>`. A historical record with a different name is **not**
the canonical record; don't import it as though it were, silently overwrite
it, or delete it as part of a new no-op plan. Keep legacy aliases protected
by their owner until a separately approved cutover. For already-existing
canonical records, verify both origins, WAF, rate and lifecycle policies
first, enable publication with the verification object and import before
planning. Do not set `publish_dns = false` on an adopted state already
managing live DNS. If a legacy origin/alias is still exposed but cannot pass
the security checks, stop and coordinate a safe cutover with its owner.

If no previous state owns a resource, the following are authorized adoption
commands after founder review. Substitute actual values, never placeholders.
If a server or VNI already belongs to this vRack, import its attachment instead
of attempting a duplicate attachment (use the actual values; angle brackets
below are documentation placeholders):

```sh
# Legacy attachment, only when already present:
tofu import -var-file=staging.tfvars 'ovh_vrack_dedicated_server.staging["gateway"]' '<vrack_service_name>/<numeric_server_id>'
# Configurable VNI, only when already present:
tofu import -var-file=staging.tfvars 'ovh_vrack_dedicated_server_interface.staging["api"]' '<vrack_service_name>/<vni_uuid>'

# Founder-created US buckets, using the configured prefix and account:
tofu import -var-file=staging.tfvars 'cloudflare_r2_bucket.staging["segments"]' '<account_id>/<prefix>-segments/us'
tofu import -var-file=staging.tfvars 'cloudflare_r2_bucket.staging["backups"]' '<account_id>/<prefix>-backups/us'
tofu import -var-file=staging.tfvars 'cloudflare_r2_bucket.staging["exports"]' '<account_id>/<prefix>-exports/us'
```

Substitute the correct role/address for each existing attachment. Imports change local state and require the same authorization as
other infrastructure management. Do not import already-owned infrastructure
from another environment. An existing staging vRack can simply be looked up
via `vrack.existing_service_name`; if approved to adopt it as a managed vRack
instead of looking it up, use its verified plan and
`tofu import -var-file=staging.tfvars 'ovh_vrack.staging[0]' '<vrack_service_name>'`.
Audit imported buckets' lifecycle immediately, as above. Fail on an
unexpected jurisdiction or an import that would replace a bucket/attachment.

### Stage 1: vRack, R2 and host declarations

Only after the setup and initialization above:

```sh
tofu plan -input=false -var-file=staging.tfvars -out=staging.tfplan
tofu show staging.tfplan
```

Review the plan against both service IDs, the authorized vRack and the
three expected staging-only US buckets. Expect only the optional one vRack,
the two attachments and three buckets (or their already-imported state);
no DNS, server purchases, deletes, replacements or unrelated changes.
Fail closed on surprises, unavailable APIs or a changed offer. Obtain founder
approval for that exact plan, then and only then:

```sh
tofu apply -input=false staging.tfplan
tofu output -json host_inventory > staging-inventory.json
tofu output -json r2 > staging-r2.json
tofu output -json nftables_by_host | jq -er '.gateway' > gateway.nft
tofu output -json nftables_by_host | jq -er '.api' > api.nft
```

The inventory, R2 output and rendered firewall files can contain operationally sensitive
addresses. They are for local handoff; do not commit or share unredacted.
Delete the exported files and old saved plans when no longer needed. Keep the
encrypted state and lock file.

Host/service handoff: the gateway host runs the Mesh `gateway` and
`loader`; the API host runs the Mesh `api`, `worker`, Postgres and
ClickHouse. T0.4.3 consumes the inventory (numeric IDs and selected VNI
included), private addresses and per-role nftables output, and the R2 output
for service endpoint and bucket names. Configure each public Mesh process
with the correct hostname/TLS certificate on 443; bind database listeners
to the private NIC/TLS ports in the inventory and keep nonpublic services
off the public NIC. Use the founder-approved WireGuard and internal TLS
configuration. T0.4.4 delivers service-specific R2 permissions and other
credentials through systemd credentials; neither the inventory nor the
root contains runtime keys. Do not start a gateway that accepts ingest
until the R2 acceptance check passes. T0.4.5 owns deploy/rollback.

Host configuration (T0.4.3) must install and verify the WireGuard path,
private networking and these rules before DNS publication. Review the rules
against the actual NIC names, maintain OVH out-of-band recovery access and
check `nft -c -f <rendered-file>` on Ubuntu 24.04 before applying via the
configuration tool. The table is replaceable/idempotent
([nftables documentation](https://manpages.ubuntu.com/manpages/noble/man8/nft.8.html))
and does not flush unrelated tables; still check for conflicts with other
firewall managers. Verify freshly opened SSH sessions over the VPN, peer
connectivity to the intended TLS database listeners, rejection of public SSH,
database and non-Cloudflare TLS connections, persistence through reboot and
valid Mesh origin certificates for the correct hostnames. No SSH provisioner
or firewall command is run by this root. Include the OVH edge audit, check
both public and private listeners, and record the host/R2 acceptance evidence
for the publication gate.

### Stage 2: staging DNS

Only after T0.4.3 has secured both hosts and Mesh serves TLS on 443, the founder
must confirm an active Cloudflare zone, valid edge and origin certificates and
no conflicting DNS records or per-host rules. The zone must already use
[Full (strict)](https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/full-strict/),
minimum TLS 1.2 or 1.3 and Always Use HTTPS. The root reads and checks these
settings but does not change the shared zone or any production rules. Check
that SSL configuration rules do not override them for these hostnames.

**Required Cloudflare zone-owner verification.** Even for a dedicated staging
zone this root does not manage its zone-wide rulesets. Cloudflare has one
entry point ruleset per phase; adding a staging-only ruleset must not replace
another owner’s protections. The founder/zone owner must review the active
rules and any skip/override rules, merge intentional changes outside this root,
and record evidence that all of the following hold:

- `zone_owner_verified`: the zone is the intended account/domain, the TLS
  settings above apply to the actual staging hostnames, and an identified
  owner is responsible for effective (not just proposed) WAF/rate rules.
  The owner confirms scoped changes do not overwrite unrelated rules.
- `ingest_rate_rule_verified`: an enabled, effective edge rate-limiting
  rule in `http_ratelimit` covers the actual ingest hostname
  `ingest-staging.<zone>`, including `/v1/batch` and `/otlp/` routes
  (and any still-live legacy ingest names). Record the actual per-source-IP
  counting window, request threshold, mitigation timeout/action and rule
  reference; confirm the paid/free zone supports them. The gateway's own
  token buckets are additional protection, not a replacement.
- `admin_waf_verified`: effective `http_request_firewall_custom` blocks
  access to the admin hostname from sources other than the founder's fixed
  approved IPs and blocks `/v1/admin/*` on non-admin staging hostnames
  (including both canonical names and any old aliases). Verify the API
  enforces the admin hostname and staff/session authorization too. This
  root publishes **no admin DNS**; if no admin hostname is served, require
  the admin paths to be unavailable on all public staging origins and
  record that fact. Any future admin DNS publication requires the actual
  admin hostname allowlist and path binding first.
- `r2_lifecycle_verified`: the US bucket identities and lifecycle
  verification above passed, with no object expiration.
- `host_network_verified`: the host/service handoff, direct Mesh TLS,
  WireGuard, host firewall and OVH edge firewall audit passed.

Retain a protected, timestamped review (rule revisions/references, host/R2
acceptance, owner approval and evidence for the exact hostnames and CIDRs),
not just a verbal assumption. Set all five
`publication_verification` flags to true and its `review_reference` to
a nonsecret reference to that evidence **only** after verification. Missing
flags default false and DNS resource preconditions block the plan. These
are explicit external attestations, not automated validation of WAF/rate
rules, live host rules or R2 lifecycle; Tofu cannot detect their later
external drift. Reverify before consequential plans and on changes; stop
traffic/repair via the authorized operator procedure if protection is lost.

Set `publish_dns = true` in the local tfvars. If a staging name already exists
and is approved for adoption, import its existing A record with
`tofu import -var-file=staging.tfvars 'cloudflare_dns_record.staging["gateway"]' '<zone_id>/<record_id>'`
(or key `api`), following review of its ownership. Do not leave duplicate
A/AAAA or CNAME records. Plan again and review the new saved plan before any
apply. After stage 1 it must contain only the expected two proxied A records
(or no changes for adopted records) and no other zone changes. Apply the
newly approved plan; verify both HTTPS paths use direct Mesh TLS through
Cloudflare, and confirm the effective edge and host policies again. DNS
is not a load balancer and turning
`publish_dns` off after publication is **not** a routine rollback: the
lifecycle guards reject automatic deletion/detachment/termination. Any
teardown, DNS change or replacement requires founder approval and an explicit
reviewed change to the corresponding guard. Do not use `tofu destroy`,
`-auto-approve`, or `-target` for this workflow.

## Checks and acceptance

Credential-free checks available now:

```sh
# From the repository root (standard library only):
python3 -B -m unittest discover -s infra/tofu/tests -v
bash -n infra/tofu/tests/qualify.sh
```

The source checks inspect the actual source for the bounded resource set, pinned
providers, enforced encryption, one-vRack/two-host mapping, explicit DNS
publication, VNI identity, R2 jurisdiction, verification gates and narrowly
scoped default-deny firewall rules. The lifecycle checker tests use synthetic
GET responses, including failed/malformed responses and forbidden expiration.
These checks are not an HCL parser, provider validation or a network test.

For repeatable **credential-free qualification** on a disposable Ubuntu
24.04/Linux worker with OpenTofu in the supported version range and the
stock distro nftables installed:

```sh
# No account credentials, no live state, no plan/apply.
bash infra/tofu/tests/qualify.sh validate
# On the disposable worker with CAP_SYS_ADMIN and CAP_NET_ADMIN
# for a fresh network namespace (or run as root there):
bash infra/tofu/tests/qualify.sh firewall
```

The validation mode copies only this root's declared source and lock into
scratch storage with a new HOME, sanitized environment and disposable
encryption input. It runs `tofu fmt -check -recursive`,
`tofu init -backend=false -input=false -lockfile=readonly`, and
`tofu validate`, and checks the lock stays byte-identical. Registry access
to download the two locked provider packages is needed; account APIs are
not. The firewall mode renders the **actual** nftables template using Tofu's
`templatefile` with synthetic IPv4/IPv6/admin CIDRs and both empty and
nonempty peer-port sets, and checks each rendered file using
`nft -c -f` in its own fresh network namespace. It never installs rules;
namespace or syntax failure is a failed check, not a skip. The script cleans
up its scratch files. Record exact versions and command outputs; these are
syntax/schema qualifications, not live packet delivery, host rule install,
policy attestation or the no-drift gate. Neither mode has been run here
because the required binaries are unavailable.

T0.4.2's actual gate is **a no-op plan after apply**, after both stages and the
host firewall handoff. With the same inputs, credentials, encryption key and
unchanged Cloudflare IP ranges:

```sh
tofu plan -input=false -detailed-exitcode -var-file=staging.tfvars
```

Exit 0, with no changes, is the pass condition; exit 2 indicates changes/drift,
and exit 1 indicates failure. Save redacted evidence of the command, timestamp,
exit code, summary and provider versions after real provisioning, without
including account IDs, host addresses, tokens, state or full plan JSON. Do not
claim the gate from the static checks or a mock plan.

**Implementation status:** 10 source-level checks and 5 offline lifecycle
checker tests pass; qualification script shell syntax passes. Binary/provider
validation, nftables qualification, external policy/host acceptance and the
real T0.4.2 plan/apply/no-op evidence remain pending. None is inferred from
the source or synthetic fixtures.
