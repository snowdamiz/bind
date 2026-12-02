# Staging host configuration — T0.4.3

**Not staging-ready.** The source is a recovery of Bind #25,
`02063c2b7da2c0ef62263b44d0f022ccea17995a`, with selected ClickHouse
corrections from `6459afa605a0cd822415079fd8a4e872e797e668`. The
local restack preserves #25's original head and incorporates the landed
#24 credential contract and #48 network contract from `9987dba3`.
The authoritative network handoff is Bind #48, in
[../tofu](../tofu/README.md), not the historical inventory or firewall.
This implementation has **not** connected to any host, read operational
keys/credentials, installed packages, mutated networks/disks/accounts, or
applied an infrastructure plan. It does not mark `host_network_verified` or
publish DNS and has no staging smoke receipt. See the
[local qualification receipt](../../docs/gates/staging-host-config.md).

## Staging placement

| #48 key | Mesh services | Other services | Origin | Private IPv4 (fixture) |
| --- | --- | --- | --- | --- |
| `gateway` | `bind-gateway@a/b`, `bind-loader@0` | WireGuard, Tang, node exporter | `https://ingest-staging.example.invalid` | `10.42.0.10/24` |
| `api` | `bind-api@a/b`, `bind-worker`, `bind-worker-sandbox` | WireGuard, Tang, PostgreSQL 18, ClickHouse 26.3 LTS with embedded Keeper, node exporter | `https://api-staging.example.invalid` | `10.42.0.11/24` |

No extra host, database leader relay, HTTP routing intermediary, plaintext
origin port, slot-specific public port, ClickHouse query intermediary, or
WebSocket/gRPC bridge is deployed. Cloudflare reaches the two Mesh origins
directly on TCP 443 (D21). There is one staging PostgreSQL cluster and one
ClickHouse node; this is not a production HA configuration.

## Authoritative #48 handoff and the fixture

- [scripts/prepare_inventory.py](scripts/prepare_inventory.py) takes a
  **local document in the `tofu output -json` shape** and creates a new
  Ansible JSON inventory (YAML-compatible), mode 0600, refusing overwrite.
  It does not invoke Tofu or fetch anything. It consumes the named values
  `host_inventory`, `nftables_by_host`, `r2` and `origin_https_urls`
  with their original keys **gateway** and **api**. It retains the numeric
  server IDs, VNI UUID/null, literal NIC names, private address **with /24**,
  peer IP and allowed TCP ports, WireGuard interface/port, origin
  hostname/443, R2 US endpoint and all three bucket names. The DB host is the
  API private address, incl. when clients reside on that machine.
- The importer verifies per-role firewall structure against the current
  `../tofu/templates/staging.nft.tftpl` for consistency only. It keeps
  the original exported string and its SHA-256, not a new render. The host
  role copies those exact bytes, validates with `nft -c -f`, checks the
  installed digest, and loads them with a dedicated boot unit. It never
  adds listeners, opens a new port, or flushes unrelated tables.
- [inventories/staging/tofu-output.fixture.json](inventories/staging/tofu-output.fixture.json)
  and [inventories/staging/hosts.json](inventories/staging/hosts.json) are
  purely synthetic, including TEST-NET public CIDRs, RFC1918 links,
  documentation IPv6 and an invalid DNS zone. The synthetic fixture follows
  the #48 **example's missing peer ports** rather than pretending they
  were provisioned. The fixture is explicitly denied by every executable
  playbook before making a connection. It is for syntax, inventory and
  template validation only.
- An eventual founder-reviewed operational handoff lives **outside the
  repository**. Never commit real exports or inventory, pass credentials
  through inventory, or substitute other IPs/ports/hostnames on top of the
  reviewed output. Only an operator with explicit live authorization can
  produce it. The generated inventory is initially unapproved, even in
  non-fixture mode. Supplement it using external per-host/group variables,
  not overrides of #48 fields. The controller's preflight requires both
  hosts, a reviewed inventory, verified console recovery, network and
  firewall ownership audits, exact SHA-256, matching VPN address and
  founder-supplied SSH user CA / WireGuard peers. No public SSH bootstrap.
- The supplemental nonsecret host variables are `wireguard_ip`,
  `wireguard_address`, `wireguard_peers` (each `name`, public
  `public_key`, exact IPv4 `allowed_ips` /32, optional `keepalive`),
  `base_ssh_trusted_user_ca_pubkey`, `disk_encryption_data_device` (stable
  `/dev/disk/by-id/...`), `disk_encryption_luks_uuid`,
  `disk_encryption_tang_thumbprint`, and explicit reviewed approval flags
  (see [playbooks/preflight.yml](playbooks/preflight.yml),
  [playbooks/storage.yml](playbooks/storage.yml)). The initial WireGuard
  transport, its host key, SSH CA and the data device enrollment are
  prerequisites, not generated using fixture placeholders. Do not
  override the guard or host scope with Ansible flags.

## Roles and safety fences

| Paths under `roles/` | Contract |
| --- | --- |
| `private_network/tasks/main.yml`, `private_network/templates/vrack.yaml.j2` | Literal private NIC from #48, static /24, DHCP and RA disabled, no private default route (IPv4 or IPv6). Public interface remains provider-managed. |
| `wireguard/{tasks,templates,handlers,defaults}/` | Approved unique admin peer /32s in separate non-overlapping VPN subnet; root-only already-provisioned host key, no embedded private key; boot-persistent VPN. |
| `firewall/{tasks,templates,handlers,defaults}/` | Byte-for-byte #48 table file `/etc/nftables.d/bind-staging.nft` and `bind-firewall.service`; validates and reads back the digest; no synthesized policy or flushing unrelated tables. |
| `disk_encryption/{tasks,templates,files,handlers,defaults}/` | Stable device and expected UUID, LUKS2, pre-enrolled pinned peer Tang, exact backing mapper, ext4, verified mount; root-owned boot verifier. No destructive formatting, filesystem creation, key generation, blind Tang enrollment or fallback plaintext writes. |
| `base/{tasks,templates,handlers,defaults,files}/` | Ubuntu 24.04, SSH certificate-only access on VPN address, root/password login disabled, sysctl hardening, unattended security updates, 7-day journald/core retention with a bounded root-only core pipe collector, kill-switch defaults. SSH socket activation is replaced by the VPN-bound service; the historic operations-agent account stays disabled pending its separately owned runbook. |
| `tls/{tasks,defaults}/` | Public internal CA and distinct DB cert/key pairs; verify chain, private IP identity, and key match on the eventual host; root-owned regular key files 0640 with separate PostgreSQL/ClickHouse key-reader groups. No shared private-key group, self-signed trust placeholders or origin private key material. |
| `postgres/{tasks,templates,handlers,defaults}/` | Direct private TLS/SCRAM on 5432 (exact host /32s), Unix maintenance socket, separate roles and server timeouts; prevent package-default cluster on plaintext storage. The role prerequisites match the landed #49 migration bootstrap, including the separate dispatcher role without any password or dispatcher unit. The opt-in bootstrap rejects noncanonical existing role attributes and memberships, without silently altering or revoking them. pgBackRest AES-256-CBC configuration scaffold only; HA and backups disabled. |
| `clickhouse/{tasks,templates,handlers,defaults}/` | 26.3 LTS on API private address; HTTPS 8443, secure native TCP 9440 and secure Keeper 9281 locally, disable plaintext/default external listeners and default anonymous account. Separate credentials for migration/admin/runtime roles. Local encrypted hot/cold layout, no unqualified R2 cold volume or ambient credential fallback. |
| `bind_services/{tasks,templates,handlers,defaults}/` | Role-specific dedicated identities, no supplementary key-reader groups, no plain secret environment files. Only origin units get bounded/ambient `CAP_NET_BIND_SERVICE`; other services get empty capability sets. Units installed, not enabled or started. Separate native-TLS/runtime qualification assertions. |
| `monitoring/{tasks,templates,handlers,defaults}/` | Node exporter private address only on 9100; CH metrics inherit private listener. No public metrics/readiness listener and no added firewall openings. |

The storage role assumes the founder has separately selected and provisioned
LUKS2 and ext4, and enrolled a pinned, exact cross-host Tang policy. It
refuses a missing/mismatched state and mounts only that device. It validates
an existing mount before writing any data, then uses
`bind-encrypted-data-ready.service` and `BindsTo=` with
`AssertPathIsMountPoint=/srv/bind` on dependent service units. The underlying
unmounted directory is root-owned and inaccessible. These are guards, not
evidence of a successful boot or unlock. The full play checks peer policy
before any role executes. Standalone storage/database/edge playbooks
require their predecessor steps and the same reviewed operator inventory.

### Restricted core dump storage

Plan §15 treats dumps as customer data. A normal kernel core filename is
written using the crashing process's context, so a root-only directory cannot
be the destination for nonroot Mesh services. The Linux
[core(5) pipe contract](https://man7.org/linux/man-pages/man5/core.5.html)
instead invokes the handler as root in the initial namespaces. For piped
dumps, the handler must enforce its own size limit; see also the kernel's
[core_pattern and core_pipe_limit documentation](https://docs.kernel.org/admin-guide/sysctl/kernel.html#core-pattern).

The base role installs a root:root 0700 collector and a root:root 0600
host-profile/device configuration before enabling the pipe. It admits
only ordinary dumpable processes with the exact UID and primary GID
of one of the local dedicated Bind users (as placed by #24); all other
identities are omitted. It does not change a service's UID, groups,
filesystem permissions or capabilities, and leaves `fs.suid_dumpable=0`.
The directory `/srv/bind/coredumps` remains root:root 0700. Every
collection or cleanup rechecks the exact LUKS mapper and verifies the
held root and store directory descriptors against the mapper device.
No symlink, unapproved directory, or ordinary OS-disk fallback is used.
Completed dump files are root:root 0600; no dump data enters logs.

Limits are explicit: at most two kernel pipe helpers, one store writer
or sweeper, 60 seconds of collector deadline, 4 GiB per dump, 8 GiB
aggregate file bytes, 32 files, and a 2 GiB minimum free-space reserve
at admission. Oversized, interrupted or quota-rejected dumps are
omitted, not retained as complete files; the collector never evicts
young dumps to admit another. A daily persistent timer and each
accepted collection sweep files aged at least seven days. Unavailable
or invalid storage stops collection and cleanup, rather than creating
a directory on an unverified device. Actual kernel invocation and
restart/boot ordering (including any OS crash handler), dumpability,
failure behavior, and disk pressure still require the disposable
Ubuntu qualification; the synthetic Linux tests do not set sysctls or
trigger actual process crashes.

The optional PostgreSQL bootstrap verifies the existing role catalog
against the seven canonical restricted #49 roles. It rejects wrong
login/inheritance/security attributes and role-membership edges in
either direction. The separate operations agent keeps only its original
nondelegable `pg_monitor` membership. Validation and role creation,
timeouts, and that grant are atomic; an error stops the existing psql
`ON_ERROR_STOP` invocation before database creation. Any existing
noncanonical role requires operator review rather than automatic
privilege remediation.

The five selected integrated ClickHouse templates are
`20-storage-policy.xml.j2` (distinct local cold path),
`30-keeper.xml.j2` (replicated table defaults),
`40-metrics.xml.j2` (server-level access controls and dedup window),
`50-access-profiles.xml.j2` (noncolliding migration/profile ownership),
and `init-roles.sql.j2` (privileged bootstrap distinct from SQL-versioned
runtime roles). The staging storage policy deliberately remains local
until its gate and credentials are ready. The historical multi-node,
parallel plaintext slot and obsolete routing configurations were not recovered.

## T0.4.4 and T0.4.5 contracts

The host role resolves the service users and systemd unit names for its
OpenTofu host profile directly from the landed **Bind #24** manifest. It
installs only the generated
`../secrets/systemd/<placed-unit>.d/20-credentials.conf` for those units,
with root:root ownership and mode 0644. The paths in the drop-ins point to
the corresponding unit's encrypted files under
`/etc/credstore.encrypted/bind-current/<unit>/`; the sandbox receives
only its dedicated Postgres credential. No role creates or copies a
plaintext fallback store, including the base hardening role.

The host role also installs the public manifest and the exact matching
receiver and validation module under `/opt/bind/secrets/`, as required
by #24's delivery interface. It refuses an existing non-root-owned,
writable or linked directory in that path and copies only those three
nonsecret files as root:root 0644. It does not copy an encrypted source
document, an age key or a host key, invoke the receiver, or grant sudo.
The scoped sudo policy, host-profile authentication, drained delivery
and rollback remain separate authorized operator actions.

Before credential delivery or Bind unit installation, the founder must
separately provision both fixed paths on the verified `bind-data` LUKS2
filesystem (including persistent mount ordering):

- `/etc/credstore.encrypted`: an existing root:root 0700 directory, with no
  nested mounts. A directory on the ordinary OS filesystem is not sufficient.
- `/var/lib/systemd/credential.secret`: an existing private, nonempty,
  single-link root:root regular file (0400 or 0600). Its parent directory
  `/var/lib/systemd` must also be on the approved mapper; a file-only bind
  mount on an unencrypted parent would not protect future key replacement.

The read-only `bind-assert-encrypted-credentials` helper runs the existing
exact mount/device/LUKS UUID verifier, then compares the filesystem device
IDs of both paths (and the key's parent) with the verified mapped block
device. It rejects missing paths, symlinks, unsafe ownership/modes and
nested mounts in the credstore. It never opens the key or reads credentials.
The storage role installs and runs the guard; the Bind service role runs
it again before installing drop-ins and never creates a fallback credstore.
Each Bind unit requires and is ordered after the non-latching
`bind-encrypted-credentials-ready.service`, which checks the paths in a
separate root oneshot before systemd loads that unit's credentials. Both
units require the credential path mounts. No role formats or migrates data,
creates the host key, or generates a substitute encrypted-store layout.
The operator must also run this guard successfully immediately before any
#24 credential delivery or rollback; the standalone #24 writer is not
wrapped or changed here. Never bypass the guard by invoking the writer
directly onto unverified paths. No founder approval or real host qualification
has been obtained for this layout.

Actual
`LoadCredentialEncrypted=` and origin TLS path assignments belong to
those generated drop-ins:
`BIND_TLS_CERT=%d/tls_certificate_pem` and
`BIND_TLS_KEY_PATH=%d/tls_private_key_pem`. No origin private key is
distributed by this directory. The two database TLS server keys are
separate from origin/systemd service credentials; provision and authenticate
their trust chain out of band before DB configuration. No runtime secret
values are included in the inventory, SQL or unit templates.

The Mesh environment contract is provisional until actual services consume
it: `BIND_LISTEN_ADDR=0.0.0.0:443`, `BIND_TLS_HOSTNAME`,
`BIND_PRIVATE_LISTEN_ADDR`, `BIND_PG_HOST` (private IP),
`BIND_PG_SSLMODE=verify-full`, and direct ClickHouse HTTPS / R2 values.
Current `services/gateway/main.mpl` and `services/api/main.mpl` are
health stubs serving 8081/8082, not `HTTP.serve_tls` implementations.
The role does **not** create `/etc/bind/native-tls-qualified` or
`/etc/bind/service-runtime-qualified`. T0.4.5 must qualify the concrete
release and credentials and invalidate any old qualification at each
release, then activate only one origin slot at a time until Mesh port
sharing (M30) is proven. No second plaintext listener or route is a
workaround. T0.4.5 owns rollback and smoke.

## Unresolved handoffs to #48 / founder / service owners

1. **Tang:** the historical synthetic negative fixture omits TCP 7500.
   The updated #48 example explicitly permits the peer's Tang listener
   on both hosts. Actual reviewed Tofu output must retain that peer-only
   port before storage configuration. This role never
   inserts a compensating firewall rule.
2. **Private monitoring:** the example omits node exporter TCP 9100 on
   both hosts and ClickHouse 9363 on API. For each desired *remote* scraper,
   select its placement and only the necessary destination port in #48
   (only the other machine is authorized by that policy); local scrape
   needs no peer opening. Service metrics/readiness port(s) and private
   bind behavior await the actual Mesh runtime contract. No extra
   operations host/firewall access is inferred.
3. **Real host facts:** confirm OVH edge policy on both origins, delivered
   numeric IDs/VNIs/NICs, subnet and all route nonoverlap, no competing
   DHCP/Netplan/cloud-init/firewall managers, no preexisting unencrypted
   DB cluster or old listeners, and out-of-band recovery. Prove newly
   opened VPN SSH sessions and persistence across reboot. Do not start
   from an unverified historical host configuration.
4. **TLS/application:** verify hostname-matching certificates from T0.4.4,
   direct real Mesh native TLS handshake on 443, client certificate
   enforcement when M27 lands, M28 HTTP/2/gRPC and native WebSocket
   support as needed, and correct rejection of other origin traffic.
   Validate internal TLS verify-full in real clients. The app origin,
   admin hostname/edge WAF and actual API routing are separate contracts;
   #48's two origin URLs do not supply a third hostname. Do not publish
   DNS simply because a unit template renders.
5. **R2/database acceptance:** T0.4.4 must deliver scoped credentials,
   secure ClickHouse local bootstrap identity and correct per-role
   settings. The loader intentionally has no ClickHouse write credential or endpoint; the recovered protocol delegates that authority to a separate dispatcher. Recover and qualify that writer with its own identity before runtime qualification. Run migration and authenticated TLS/role tests, restore and
   lifecycle gates. #48's US endpoint/buckets are handoff data, not
   permission to ingest. No backup, cold-volume or failover gate claimed.
6. **Storage qualification:** validate the installed Ubuntu Clevis/Tang
   version's list/pin metadata format and pinned enrollment evidence in a
   disposable host. The checker fails closed if it cannot verify the
   thumbprint, including when the CLI omits it. Verify fresh unlock,
   mapper identity, absence of unencrypted fallback, reboot, missing-peer
   failure and retention before using any real data. Founder owns disk
   selection and initial recovery-key/advertisement provisioning.

## Offline validation / CI

From the repository root, with **synthetic inputs only**:

```bash
python3 -B infra/config/scripts/validate.py
# Full template/YAML validation when PyYAML and Jinja2 are preinstalled:
python3 -B infra/config/scripts/validate.py --render
# Real SQL against a new socket-only disposable PostgreSQL 16+ cluster:
python3 -B infra/config/tests/postgres-bootstrap.py --bindir "$(pg_config --bindir)"

# Safe offline Ansible CI (ansible-core/lint tooling must already be available):
cd infra/config
ansible-inventory --list
for p in playbooks/*.yml; do ansible-playbook --syntax-check "$p" || exit; done
yamllint .
ansible-lint --offline
```

The validator compares a regenerated inventory to the committed fixture,
runs negative controls for invalid/changed #48 handoffs, WireGuard and
Tang, checks credential-storage metadata against a synthetic mapper with
negative controls for plaintext/wrong-mapper paths, missing/linked paths,
unsafe permissions and nested mounts, checks service privileges and source
credential hygiene, and renders
the selected Mesh units using strict scalar substitution into disposable
directories. It runs the actual T0.4.4 `audit-secrets.py --systemd-only
--host gateway|api --systemd-dir <render-dir>` against the base units
and **the matching generated drop-ins**. `--render` also renders every
placed Jinja template and compares the Mesh output to the scalar rendering.
Neither mode applies anything, reads real host state, or generates keys.

The full Ansible inventory/syntax/lint/render lane passed locally on the
restack (see receipt). A fresh hosted qualification and review are still
required, along with a real Ubuntu 24.04 disposable systemd/network fixture with nftables
syntax/boot persistence and no public SSH/DB/metrics, WireGuard/Tang/mount
failure controls, effective DB configuration and SCRAM/HTTPS/role gates,
credential visibility by Unix identity, package versions and pinned signing
key review, actual Mesh native TLS/health/DB connectivity and the
T0.4.5 deploy/rollback gate. The final T0.4.3 check remains
`make smoke ENV=staging` on founder-approved real staging; it was not run.
The current Makefile defines `smoke` for `ENV=local` only; staging
smoke is not implemented or qualified.
