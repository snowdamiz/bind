# T0.4.3 recovery evidence — 2026-12-01 UTC

Scope: `infra/config/` only. Local source archive recovery from #25
`02063c2b7da2c0ef62263b44d0f022ccea17995a`, with the five selected
`6459afa605a0cd822415079fd8a4e872e797e668` ClickHouse templates listed in
[README](README.md), reconciled against the existing #48 `infra/tofu/`
source contract and T0.4.4 generated drop-ins. The local source entries
were hash-verified during extraction. No Git command or remote operation
was run. No operational inventory, key, credential, host connection,
package installation, systemd start, or infrastructure apply was performed.
The temporary extraction and render directories were removed.

**Machine:** isolated Linux cloud development machine, 4 CPUs / 19 GB RAM,
Python 3.13.16, Ruby Psych 5.3.1. No Ansible, nftables, PyYAML or Jinja2
available. These are focused offline checks, not live qualification.

| Command / artifact | Result |
| --- | --- |
| `python3 -B infra/config/scripts/validate.py` fixture/unit suite | **PASS**, 11 tests, including negative controls for wrong/swapped firewall, bad peer policy, bad R2/hostname, synthetic-as-live, WireGuard, pinned Tang and isolation invariants. |
| CLI `prepare_inventory.py` on the committed synthetic output, into a new temporary path | **PASS**, exact generated fixture bytes, 0600 mode; refuses overwrite and rejects TEST-NET without `--fixture`. Reports both Tang, both node exporter and API ClickHouse metrics peer-port gaps. |
| Ruby Psych syntax parse of every `*.yml`, `.ansible-lint`, `.yamllint` | **PASS**, 37 files. Not equivalent to Ansible syntax/lint validation. |
| `sh -n infra/config/roles/disk_encryption/files/assert-encrypted-mount.sh` | **PASS**. The helper was not run on real devices. |
| Python AST parse of every `*.py` in `infra/config` | **PASS**, 4 files. |
| Rendered T0.4.4 audit: `--systemd-only --host api --systemd-dir <temp>/api` | **PASS**, actual rendered API, worker and sandbox base units + matching generated drop-ins. |
| Rendered T0.4.4 audit: `--systemd-only --host gateway --systemd-dir <temp>/gateway` | **PASS**, after removing loader ClickHouse settings that did not belong to the recovered loader consumer. Its separate dispatcher will own ClickHouse write access; the T0.4.4 allowlist was not broadened. |
| `validate.py --render`, `ansible-inventory --list`, all Ansible syntax/lint, nftables parser and disposable-host checks | **NOT RUN**, missing dependencies or host fixture. CI needs the lanes described in README. |
| `make smoke ENV=staging` | **NOT RUN**. Actual staging hosts, certs, native Mesh TLS/runtime, credentials and other founder prerequisites are not qualified. |

The historical negative fixture omits cross-host Tang on TCP 7500 and remote
metrics. The updated #48 example includes peer-only Tang; optional metrics
ports remain an explicit handoff, not local firewall overrides. The
gateway/API source currently contains only health stubs; direct native TLS
and service-level private-listener qualification are required before the
origin units can be activated. The separately recovered dispatcher must receive its own scoped ClickHouse writer credential at runtime, not the loader identity. See README for
the complete pre-publication and CI checklist.

**Gate status: source recovered; staging smoke and live network/security
qualification remain open. Do not mark T0.4.3 passed or publish DNS.**

## #25 R1 P1 — credential backing and hosted lint repair

Inspected the exact [hosted run 46730582973](https://github.com/snowdamiz/bind/actions/runs/46730582973),
job `142940513003` at `e32d8be1dc7635aaeda5b216e73888013c60f426`.
Fixture audit, tool install, strict template rendering, synthetic inventory
resolution and all six playbook syntax checks succeeded. The subsequent
`ansible-lint --offline` failed (exit 2): 37 fatal violations (9 unnamed
imports, 15 role-variable prefix findings, 8 line lengths, 2 comment
findings, 1 document start, 1 read-only systemctl idiom and 1 handler idiom).
Corrected these in source: named imports, folded expressions/argument
lists, role-prefixed variables, quoted firewall task names, explicit
immediate handler flush before network readback, and the JSON fixture
extension (byte-for-byte unchanged content, inventory path updated).
The read-only firewall state query has a targeted idiom exception rather
than substituting a mutating service action. No lint profile, workflow,
approval flags or firewall policy were loosened.

The credential storage check verifies the approved LUKS2 mapping and
requires both fixed paths and the host key's parent to have the mapper's
actual filesystem device ID. Missing/unapproved paths fail; there is no
create-directory or key-initialization fallback. A separate, non-latching
systemd dependency checks storage before Bind unit credential loading.
The storage role and service installer also check the contract.

| Focused check | Result |
| --- | --- |
| `python3 -B infra/config/scripts/validate.py` | **PASS**, 15 tests (4 new credential-storage tests, with synthetic metadata, negative backing/permission/type/link/mount controls, mocked LUKS failure and actual findmnt parsing of an explicit synthetic mountinfo file). Actual rendered gateway/API service units and #24 generated drop-in audits both pass. |
| Ruby Psych parse of YAML and lint configs | **PASS**, 37 files; all 35 `*.yml` files contain no lines over 160 characters. |
| Python AST parse | **PASS**, 5 files. |
| `sh -n infra/config/roles/disk_encryption/files/assert-encrypted-mount.sh` | **PASS**, syntax only. |
| Regenerate fixture with `prepare_inventory.py --fixture` | **PASS**, byte-identical `hosts.json`, mode 0600; temporary output removed. |
| Repeat hosted syntax/render/lint lane | **PENDING**; Ansible, ansible-lint, yamllint, PyYAML and Jinja2 unavailable locally. No installation or whole-repo build attempted. |

This is source-only evidence, not proof of the eventual host filesystem,
mount ordering, credential delivery or boot behavior. The #25 integration
requires the matching #24 credential manifest, generated drop-ins and
delivery contract as a stacked dependency, in addition to #48. The
standalone #24 delivery script is unchanged; the config guard must pass
before authorized delivery or rollback. No founder authorization has been
obtained for live provisioning/qualification, and no live cloud, disk,
key/secret access, service startup, or host change was attempted.

## 2026-12-02 local restack

The landed #24 credential and #48 OpenTofu contracts are now integrated
with the original PR #25 head on local branch
`t3/pr25-staging-host-restack`. The full offline Ansible/render lane and
focused dependency qualification ran on synthetic fixtures. See
[the current gate receipt](../../docs/gates/staging-host-config.md) for
the exact base, source, checks, and remaining acceptance holds.
