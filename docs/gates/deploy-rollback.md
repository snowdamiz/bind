# T0.4.5 — deployment rollback recovery

**Status: offline source recovery and disposable process regression only.
The real staging gate is not run / not passed.**

Recovered the deployment slice of `6459afa`, adapting the historical
dual-slot/per-service-link machinery to the current #24/#25/#48 staging
contracts. The two roles are gateway (one origin slot and loader shard 0)
and API (one origin slot, trusted worker and sandbox worker). All placed
processes use one atomic host-wide `current` link to an immutable release.
There are no service/config changes, proxy, extra origin ports, or
simultaneously active origin slots.

The source requires full artifact hashes, exact Bind HEAD / recorded Mesh
gitlink, immutable manifest identity, per-host locks, a full-rollout API
reservation, and preflight state-generation checks. Live execution
requires independent, release/host-specific trusted image/artifact
provenance, native TLS/runtime/credential/drain evidence and an actual
trusted host gate. An example inventory, arbitrary marker file, synthetic
fixture, missing or stale evidence, or wrong artifact bytes cannot
authorize it. See [the deploy contract](../../infra/deploy/README.md).
The qualified native verifier and independently authenticated CI evidence
producer do not yet exist here; they are explicit blocking handoffs.

## Focused regression

The tests package the actual generated synthetic executables and compare
on-disk SHA-256/size/manifest identities; all started processes are
temporary loopback HTTP children of a fake systemd supervisor. No Mesh
build, real unit, credential access, SSH, actual remote deployment,
installation, cloud change, or destructive disk operation occurred.
There is no mocked claim of staging readiness.

At the start of testing, this recovery checkout recorded Bind
`cb8a5432503a5bc86d33648f74f2c75d41a70872`, Mesh gitlink
`61f423a8a32eff8ab929df84c10411b17e5ff088`, and a dirty source tree.
The fixture uses that actual Git identity and **synthetic** mode; the
historical Git pin is not a current qualified native compiler receipt.
Release activation requires the exact committed integrated pin and
independent qualified provenance.

In addition to the direct tests of the Python contracts, the process
checks exercise: exact host sets and release-specific HTTP response;
all old SIGTERM stops before new starts; canary ordering and migration
once per deploy; automatic rollback on boot crash, unready second unit,
late host failure, mid-watch crash, excess 5xx and P99; manual rollback
without down migrations; critical rollback failure with pending journal;
failed initial activation; archive tamper and unsafe paths; stale Bind
SHA and Mesh gitlink; tampered rollback target; coherent rehash of replaced installed bytes and immutable ID replay; unplaced active shard;
preflight generation mismatch; host/controller/reservation locks;
migration failure; synthetic/live boundary and qualification refusal
(missing, stale, tampered, untrusted document or missing hook).

The attempted `t3 fork-exec` returned exit 75 because this cloud
environment's disk is not forkable. Only the narrowly scoped synthetic
deployment regressions (not a repo-wide test suite or build) run locally.
**Observed: 14 distinct scoped regression tests passed.** After early
runs exposed a too-short one-second synthetic startup deadline under
process contention, the fixture deadline was increased to five seconds
and duplicate systemd status queries were removed. The 13-test regression
then passed when run as independent `unittest` cases with three workers
(`Focused synthetic regression: 13/13 passed; failed: []`). A subsequent
three-case focused run against the final guard changes passed in 6.065
seconds, including the new rehashed-installed-release/immutable-ID replay
control and repeats of the mode/gitlink and independent qualification
controls. The complete scoped regression can be reproduced sequentially
with:

```sh
python3 -B -m unittest discover -s infra/deploy/tests -v
```

Final AST parsing of both entrypoints and every deployment Python source
also passed. For inspection, the final packager produced this separate
temporary synthetic `gate-receipt` bundle; these are hashes of the
actual generated fixture executable bytes, not placeholder release hashes
or native qualification:

| Artifact | SHA-256 |
| --- | --- |
| `api` | `e749d4cf44106ad57607797ae9ea19daaf0ae37a96fa7378a416823539362778` |
| `gateway` | `403de48804ab50afa32f504631a70f5e45c5185deec667f4a7137eb4b780a761` |
| `loader` | `59ad6bed3053d504a26d680b98a788e87384a41b47196a2a838005cb76d2ed54` |
| `worker` | `94664163c1e07a1465fde37bfa066bb243d50fe4a6348bbdea35d02aa53cb6dd` |

Its manifest hash was
`1e5aaea9cb689ecb53c381a1a73eb2f403380fcbbdb726ba24cdba79f4e3b076`;
it recorded the Bind SHA and Mesh gitlink above with `git_dirty: true`
and `mode: synthetic`. All fixture hosts/processes and temporary
bundles were cleaned up. The historical source pin is evidence only of
the local Git identity, not the newest integrated native qualification.

## Required staging acceptance still outstanding

The plan's check is “A deliberately broken build rolls back by itself on
staging.” It is **not met**. Founder-approved hosts and health endpoints,
native Mesh TLS/credential consumption and origin drain, shard lease and
durable Jobs drain, the release-specific verified build-image/CI chain and
actual forward-only migrations must first be qualified. Then the real
five-minute watch, direct-origin release checks, full host rollback and
audit receipts must pass. No operator marker or fixture result substitutes
for that run.


## Current combined-tree synthetic regression (2026-12-02)

Source commit: `ef35dcb314f6405ee5ed4c725e753e976cd61a2d`.
Integrated Bind main: `a823f9f` (#21); includes the prepared #25
credential-contract and host-configuration restack. The inherited Mesh
gitlink is `768c8edf54514d732982a986853ab7a8d55eeb86`.

The complete sequential deployment regression above ran in an isolated
Linux/amd64 container with networking disabled, using an exact source
checkout. All **14/14 tests passed** in 354.397 seconds. The log SHA-256 is
`3aa55dff6f7d7014de8773dd3fd1fb554ff34d01de0e809a63406a93de047340`; local receipt: `/tmp/bind-pr61-local-receipts.5WzORY/deploy-linux-run.log`.
The cases use synthetic release bytes, local fixture processes and a
synthetic systemd driver, not staging credentials or live hosts.

The preliminary macOS execution failed when the synthetic-directory
guard encountered the host's /tmp symlink to /private/tmp. The Linux
result does not weaken that guard and does not establish macOS fixture
portability or real systemd qualification.

Current staging acceptance remains **NOT RUN**. No live deployment,
native release build or host activation was performed.


## Staged parent R2 integration (2026-12-02)

The local restack `1a81348e611d828b40caa0c782d36a46db944b8d`
inherits the independently reviewed #25 R2 candidate
`fbf0f3f7eca6100d3d9136c371f06be06431ca9c` and the landed D19
pin `284e8485a86bb2f172521bd54f7b6b5b37135090`.
All deployment controller source, tests, workflow and prior gate
report bytes are unchanged from local qualified head
`51d5440863dd41f7d3ebb17021264aac8e220cdb`.
The exact parent-to-head task delta contains only the deployment
paths and gate report; ownership passes with shared. The 14/14
synthetic Linux result above qualifies that earlier source and
fixture, not a fresh combined parent run. Fresh hosted qualification
and independent review remain required after #25 lands.
