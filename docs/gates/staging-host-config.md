# T0.4.3 staging host configuration — local restack qualification

**Status: offline qualification passed; the named staging smoke check remains
open.** The existing PR #25 is unchanged remotely. This is an unpublished
local integration for the coordinator, not a deployment or merge approval.

## Exact source

- Original PR #25 head: `3b55d252ced567fac40065fa576aa6b78e122db0`.
- Landed Bind main: `9987dba3ad7c5153c84b692e37bb3e059d2394b9`
  (includes #24 and #65).
- History-preserving merge: `7839dbed3cc39982c8d83e09cd0ec15f0c6703d9`
  (both above commits are parents).
- Qualified implementation: `3c924ae2412f476fe4d51012ae9b2365ea27d5ff`,
  local branch `t3/pr25-staging-host-restack`.
- Mesh gitlink and checked-out submodule:
  `768c8edf54514d732982a986853ab7a8d55eeb86`. Mesh was not built.
- `infra/secrets/`, `infra/tofu/`, the Makefile, plan, and Mesh gitlink
  are byte-identical to the specified landed main. The existing #25
  qualification workflow is retained unchanged.

## Integration

The host service role derives its local unit names and Unix users from
the landed public credential manifest, rather than independent placement
defaults. A controller-only fixture exercises that real Ansible task file.
Gateway and loader are on the gateway host; API, worker and sandbox are
on the API host. Only their root-owned generated drop-ins are installed.
The receiver and validation module plus matching public manifest are copied
to the documented `/opt/bind/secrets/` path with root ownership, without
invoking the receiver or granting sudo. The base role no longer creates
a credential-store directory; both fixed credential storage paths must
already be backed by the verified mapper.

Origin TLS remains in Mesh on 443. Only gateway/API have
`BIND_TLS_CERT=%d/tls_certificate_pem` and
`BIND_TLS_KEY_PATH=%d/tls_private_key_pem` via their own generated
`LoadCredentialEncrypted` drop-ins under
`/etc/credstore.encrypted/bind-current/<unit>/`. The sandbox retains
only its restricted PostgreSQL password. No Envoy or other front
proxy, second plaintext origin listener, or service startup is added.
The current main has health-only services, not a qualified native TLS
origin runtime; its safeguards and the pending release qualification
markers are not relaxed.

## Local evidence (2026-12-02)

macOS arm64, Python 3.13.16. Ansible Core 2.20.12, ansible-lint 26.11.1
and yamllint 1.38.0 were installed exclusively into an isolated temporary
venv (same pins as the existing hosted workflow). OpenTofu 1.9.4 was
downloaded into the same scratch area and checked against its release
SHA256SUMS. All evaluation used synthetic inputs, empty or isolated HOME
where applicable, and no staging address, actual credential, or cloud
API request. No user OS setup, service activation, package installation on
hosts, infrastructure plan/apply, DNS publication, or Mesh build.

| Command / check | Result |
| --- | --- |
| `python3 -B infra/config/scripts/validate.py` | PASS: 15 passed, 1 skipped (real util-linux `findmnt` unavailable on macOS); both rendered credential audits pass. |
| `python -B infra/config/scripts/validate.py --render` | PASS: same suite, 52 placed strict Jinja template renders, XML/YAML/unit invariants, root ownership/install task assertions and actual controller-only Ansible role selection (6 tasks per host, 0 changes/unreachable/failures). |
| `ansible-inventory --list` from `infra/config` | PASS: synthetic inventory resolved. |
| `ansible-playbook --syntax-check` for all six `playbooks/*.yml` | PASS: databases, edge, preflight, site, storage, WireGuard. |
| `yamllint .`; `ansible-lint --offline` | PASS: production profile, 86 files processed, 0 failures and 0 lint warnings. Dependency DSA deprecation warning is nonfatal. |
| Controller-only role fixture with `-e bind_credstore_dir=/synthetic/wrong-credstore` | Expected rejection of wrong credential root on both synthetic hosts. |
| Preflight using explicit local connection and committed fixture | Expected refusal before facts or remote connections. |
| `prepare_inventory.py … --fixture`, then `cmp` | PASS: byte-identical committed inventory, mode 0600; expected gap report retained. |
| `python3 -B infra/secrets/scripts/render-dropins.py --check`; `audit-secrets.py` | PASS: all five generated drop-ins and credential policy. |
| `python3 -B -m unittest discover -s infra/secrets/tests -v` | PASS: 19/19 including synthetic host placement, role/file isolation, atomic generation/rollback, receiver and direct Mesh TLS contract. |
| `bash -n infra/secrets/scripts/roundtrip-test.sh`; `sh -n infra/config/roles/disk_encryption/files/assert-encrypted-mount.sh` | PASS: shell syntax only. |
| `python3 -B -m unittest discover -s infra/tofu/tests -v` | PASS: 16/16 including R2 lifecycle, pin and network/DNS constraints. |
| `bash infra/tofu/tests/qualify.sh validate` | PASS: actual OpenTofu 1.9.4 fmt check, readonly locked init with signed OVH 2.26.0 and Cloudflare 5.29.0 providers, validate, unchanged lock; no backend, live state, or API credentials. |
| Actual OpenTofu `templatefile` on synthetic inputs, followed by host inventory importer | PASS: both historical rendered files exactly match fixture bytes; both current-example renders with peer Tang 7500 import and retain their exact SHA-256. |
| `node --test scripts/check-track-ownership.test.mjs` | PASS: 33/33. |
| `node scripts/check-track-ownership.mjs --base 9987dba --head HEAD --labels shared` | PASS: existing workflow (evaluation) plus host infrastructure require the exact `shared` label; candidate-local simulation, not forge approval. |
| Git diff and ancestry checks | PASS: original source and landed main both retained; plan and landed dependency trees unchanged. |

The historical fixture deliberately lacks peer Tang and all three optional
remote metrics allowances. The current #48 example already includes Tang
on both peers (with 5432/8443 on API); only the three remote metrics gaps
remain in that synthetic variant. No firewall allowances were added to the
host role. The real rendered SHA-256 values are:

| Fixture | Gateway | API |
| --- | --- | --- |
| Historical | `9d201dcecd9361366488b9f67842d4483143f39b7cda6fe894751a6aa7249e2c` | `1bc94850742701426b849d38d5873f47226e557e595d0f727220d7dd0e7b56d0` |
| Current example | `b2f11aaba84a457650bd625f8ec8a4af7ebb50a12b0de4856b7cf1e736ebb560` | `6e3c15eb534a0cdaa09e423cb9a214616410af99e255172b86d919d700d34a26` |

Raw local receipts (including the provider-free templatefile test driver,
actual rendered rules, inventory and Ansible outputs) are in
`/private/tmp/bind-pr25-restack.3Lry1L/`. No real inputs are stored there.
See `infra/config/VALIDATION.md` for prior historical evidence.

## Remaining qualification

- Fresh independent Sol review and applicable hosted qualification of
  the exact eventual published head, including the unchanged protected
  workflow and `shared` label. This implementation does not run or poll
  CI while the coordinator's queue is saturated.
- Disposable Ubuntu 24.04 systemd/nftables and encrypted-volume checks:
  actual `findmnt` fixture, nft syntax in a fresh network namespace,
  effective units and cross-UID isolation, mount/boot/failure behavior,
  packages, TLS database authentication/roles. The real #24 isolated
  systemd gate is landed but was not rerun on this macOS host. These
  checks are separate from the successful static/render checks.
- Service work: qualify the actual direct Mesh TLS and service consumer
  release at the recorded pin, scopes and separate writer identity,
  private listener and origin handshake; M27/M28/M30 where applicable.
  The current root Makefile has no `smoke` target, and T0.4.5 deploy,
  health and rollback still require their own qualification. Do not
  substitute a synthetic green result for the named live check.
- Founder-controlled live prerequisites: approved OVH and Cloudflare
  accounts/servers, reviewed OpenTofu output and network/firewall ownership,
  WireGuard/SSH CA and recovery access, LUKS2/Tang enrollment and encrypted
  credential paths, destination-specific real certificates/credentials,
  scoped delivery/rollback authorization and actual DB role provision/review.
  Only once these and the service/acceptance gates are ready can the
  authorized operator qualify the two live hosts and run
  `make smoke ENV=staging`. No DNS publication or plan checkpoint is
  authorized by this receipt.

## Concurrent main advancement — final local source

The shared local `origin/main` reference advanced during the earlier
qualification to `50405c24ca072d88ed21a1c09cfc2124dce06d62` (landed #49,
#19 and #18). The specified `9987dba3` restack and its receipt remain in
the branch history. The descendant was integrated without fetching or
changing any remote state:

- Integration merge: `663b6298218e6640c781106cd22176f4a0f75d92`.
- Qualified subsequent implementation: `eacdb9168c5a6f7e436925ac8fa0552042818a9f`.
- The Mesh pin is unchanged. The previously qualified #24/#48 trees,
  plan, Makefile and service sources are unchanged in this advance.

The newly landed canonical storage bootstrap requires seven restricted
PostgreSQL migration/runtime roles. The host SQL scaffold was missing
`bind_load_dispatcher`, so it now creates that separate restricted role
if absent. This does not authorize a dispatcher login, password,
ClickHouse writer credential or service activation. The full template
check compares the actual rendered PostgreSQL role inventory (plus the
separate ops agent) against `evals/storage/bootstrap_postgres.sql`.
It also checks the ClickHouse embedded Keeper secure settings and
default replica macros, the landed events DDL's `hot_cold` policy and
cold volume, and noncollision of the XML profiles with the landed
SQL-managed profile names. This is source/render evidence, not a
database migration or TLS test.

The new ClickHouse migration README describes a three-node Keeper
ensemble and object-backed cold volume for staging/production. The
authorized two-server staging footprint here has only one ClickHouse
host, an embedded Keeper, and a local encrypted cold stand-in pending
T0.3.12. That discrepancy remains open for topology and cold-volume
qualification; this task does not add a host, change the plan, or
claim the full storage layout is accepted.

**Requalification:** the full offline Ansible/render lane passed again
on the final implementation (15 passing fixture tests, 1 macOS skip;
52 placed templates; both controller-only manifest role checks; all
six playbook syntax checks; production lint 86 files, zero failures
or warnings). The #24 and #48 synthetic tests were rerun (19/19 and
16/16); generation parity and credential audit passed. Ownership with
`shared`, ancestry, dependency identity and diff checks also passed
against `50405c2`. The same scratch directory contains
`render-50405c.log`, `ansible-50405c.log`, `inventory-50405c.json`,
`credentials-50405c.log`, `tofu-50405c.log` and `ownership-50405c.log`.
The earlier actual OpenTofu provider validation and templatefile
receipts still bind the unchanged OpenTofu and inventory source.
All staging acceptance and hosted qualification holds above remain.

## 2026-12-02 R2 — address independent review findings

**Offline implementation and focused qualification passed. No publication.**
The previous local review was against
`0eadd3df748e76eee66cb04703ea202b8f1ff34f`; its raw evidence remains in
`/private/tmp/bind25-review.8teZfC/`. The prior restack and all its receipts
remain in the same branch history.

- Exact landed main: `57a29987b7f7c0fbeffe8a441c89d424316bdf81`.
- Non-destructive integration merge: `4d96293e9ff5763a89e86d1771f57d756efc45f6`
  (parents are the reviewed head above and this main).
- Qualified implementation: `ea81f6b33a4f33a2a0dd2727d85061e9451b4e94`,
  branch `t3/pr25-staging-host-restack`.
- Gitlink and checked-out Mesh: `284e8485a86bb2f172521bd54f7b6b5b37135090`.
  No Mesh build was performed.
- The #24 credential tree, #48 OpenTofu tree, #49 canonical migration
  bootstrap and migrations, Makefile, plan and Mesh gitlink match this
  landed main. Only the existing #25 host configuration, its qualification
  workflow and evidence are changed.

### Review finding responses

1. **P1 — preexisting PostgreSQL roles:** the bootstrap explicitly creates
   restricted roles and verifies the canonical role attributes (LOGIN,
   INHERIT, no superuser, create database/role, replication, or RLS bypass)
   and membership graph in both directions. The sole existing intended
   `ops_agent` grant to `pg_monitor` is allowed with the original
   nondelegating default options. Incorrect existing principals are
   refused, not altered or revoked. Verification, creation, role timeouts
   and the intended monitoring grant are within one atomic DO statement;
   the existing ON_ERROR_STOP connection stops before database creation
   on failure. The independent fixture covers catalog and membership
   equality before/after rejection and replay. It does not qualify
   production database objects, credentials, grants or concurrent
   administrator changes.
2. **P1 — core dumps:** the original direct filename could not be opened by
   a nonroot Bind service in the private root directory. Linux
   [core(5)](https://man7.org/linux/man-pages/man5/core.5.html) documents
   the kernel pipe helper's initial-namespace root execution and the lack
   of ordinary RLIMIT_CORE enforcement for pipe dumps.
   The [kernel sysctl reference](https://docs.kernel.org/admin-guide/sysctl/kernel.html#core-pattern)
   documents numeric identity fields and the pipe concurrency limit.
   The new installed root:root 0700 helper accepts only the placed ordinary
   dumpable Bind UID/GID, rechecks the exact encrypted mapper, holds verified
   directory descriptors and lock, and writes only complete root:root 0600
   files beneath the existing root:root 0700 store. It never grants any
   Bind service write/read permissions or capabilities, and retains
   fs.suid_dumpable=0. Limits are two pipe helpers, one store writer/sweeper,
   a 60-second collector deadline, 4 GiB per core, 8 GiB aggregate bytes,
   32 files, and a 2 GiB initial free-space reserve. The same guarded
   store expires files aged at least seven days on collection and the
   daily persistent timer; no young dump is evicted, and the collector
   does not persist incomplete streams. A preexisting unsafe directory
   is refused instead of being broadened. See the host README for the
   full scope and remaining real Linux acceptance.
3. **P2 — CI path coverage:** added both actual authoritative render
   inputs, `evals/storage/bootstrap_postgres.sql` and
   `db/migrations/clickhouse/**`, while retaining the previous paths,
   workflow dispatch and validation steps. The parsed YAML assertion
   checks these exact triggers. An additional socket-only disposable
   PostgreSQL regression uses the installed Ubuntu 24.04 runner's
   PostgreSQL 16 binaries; it does not start the runner's PostgreSQL
   service or install dependencies. The protected workflow still
   requires fresh independent review.

### Failing-before and passing-after receipts

All inputs are synthetic. The earlier pinned Ansible venv and OpenTofu
binary were reused; no provider reinstall, new image pull, large build,
real credentials, service-manager invocation, host sysctl modification,
or live infrastructure operation. The actual SQL ran only in fresh
socket-only local clusters. Raw receipts:
`/private/tmp/bind-pr25-r2.q8N2UI/`.

| Test/artifact | Result |
| --- | --- |
| Before fix: `postgres-bootstrap.py` on installed PG 17.11 | **FAIL**: all 13 tested old role-attribute/membership drift cases were accepted. `postgres-before.log`. |
| Before fix: `validate.py` | **FAIL**: missing restricted kernel pipe contract and authoritative CI paths. `config-before.log`. |
| After fix: same real PostgreSQL SQL fixture | **PASS**: fresh creation, unchanged replay, eight attribute and seven membership negative controls; each negative case leaves catalog/memberships unchanged and no target DB. `postgres-after.log`. |
| Exact PostgreSQL 18.7 existing cached image (64c8b0d31e4a, ARM64), read-only/no network/nonroot/tmpfs socket-only cluster | **PASS**: actual template fresh/replay, restricted role inventory, proper DB owner, intended monitoring grant; representative wrong attribute and wrong membership both reject/roll back. `postgres18-fixture.log` and synthetic driver. |
| macOS `validate.py` and `--render` | **PASS**: 23/25 each (two Linux-only skips), both actual generated credential audits; 54 strict templates, parsed workflow triggers, installed collector/config ownership and ordering, local controller role check. `config-final.log`, `render-final.log`. |
| Existing cached Linux AMD64 runner image (9b051095e3ba), isolated read-only/no network container, writable tmpfs only, capabilities limited to UID/GID switching | **PASS**: 25/25 actual dependency-free tests, including real util-linux synthetic mount table parsing and all seven core tests. A distinct unprivileged child cannot read, list or write the root-private temporary core store. Actual descriptor/locking/file operations, quotas, expiry and negative controls; mapper/identity authorization are modeled. `linux-config-fixture.log`. |
| Actual Ansible inventory and all six playbook syntax checks; yamllint; production ansible-lint | **PASS**: 90 files processed, zero failures/warnings; pinned tools reused. `inventory.json`, `ansible-final.log`. |
| #24 synthetic tests and generated policy checks | **PASS**: 19/19; five drop-ins match. `credentials-tests.log`, `credentials-render.log`, `credentials-audit.log`. |
| #48 OpenTofu synthetic source/lifecycle tests, actual provider-free templatefile using existing 1.9.4 binary, importer | **PASS**: 16/16, identical firewall bytes/digests and current-example peer Tang handoff; regenerated inventory byte-for-byte and mode 0600. `tofu-tests.log`, `tofu-handoff.log`, `prepare-inventory.log`. Previous locked-provider validation remains bound to the byte-identical tree; no redundant provider install. |
| Track ownership and self-tests; shell syntax; git diff and ancestry | **PASS**: shared label simulation, 33/33 self-tests, exact source/dependencies/pin. `ownership.log`, `ownership-tests.log`. |

The temporary Linux containers were removed; PostgreSQL test clusters have
no external listener and are stopped/removed. No actual process core was
triggered. The tests deliberately do not access real paths, devices,
identities, or systemd state on a staging host.

### Remaining acceptance and publication holds

Fresh independent Sol review of this corrected head and all applicable
hosted checks, including the protected configuration workflow, remain
required; no push, new PR, forge merge or CI monitoring was undertaken.
Ubuntu 24.04 live disposable qualification must still check actual kernel
pipe invocation/dumpability, effective sysctl and crash-handler/boot
ordering, real encrypted mapper and absence of fallback during mount
failure, retention timer and disk pressure, systemd isolation and native
Mesh runtime/TLS. The synthetic PostgreSQL tests are not staging DB
authority or credential acceptance. The new landed Makefile has a
local-only smoke target; `make smoke ENV=staging` remains unimplemented
and unrun. All prior founder-controlled staging acceptance prerequisites
and the two-host storage qualification discrepancy remain unresolved.
T0.4.3's named check is not marked complete.
