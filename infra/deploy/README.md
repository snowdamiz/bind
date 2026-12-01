# Bind release deployment — T0.4.5 (offline recovery)

Source recovered and adapted from `6459afa:infra/deploy` under
[section 15](../../docs/plan/15-reliability-operations.md). **Not qualified
for staging.** The [#48 network handoff](../tofu/README.md),
[#25 host configuration](../config/README.md), and
[#24 credential contract](../secrets/README.md) are authoritative. The
historical same-port dual-slot switch cannot run until actual Mesh port
sharing is qualified; this executor intentionally does not implement it.

| Staging role | Exact active Mesh set |
| --- | --- |
| `gateway` | `bind-gateway@a.service` (or the single approved `@b`), `bind-loader@0.service` |
| `api` | `bind-api@a.service` (or the single approved `@b`), `bind-worker.service`, `bind-worker-sandbox.service` |

The sandbox runs the **same verified worker executable**, under the
separate identity and credentials of the already configured unit. Databases,
WireGuard, Tang, firewall and monitoring units are not switched. There are no
duplicate service templates, credential drop-ins, public health listeners,
per-slot executable links, proxy, or simultaneous origin instances.

## Release contract and commands

- `bind-deploy build`: package the four Linux x86_64 executables. The
  compiler build path checks the actual compiler's `--version` against the
  **recorded** `HEAD:vendor/mesh` gitlink and builds into a fresh directory;
  `--skip-build` collects already built executables. Neither path declares
  provenance. The manifest records the full Bind SHA, Mesh gitlink, source
  dirty flag, target, kind (candidate or synthetic), artifact sizes and SHA-256
  digests of the exact bytes archived. The controller checks the actual
  Git tree (not a docs pin, checkout submodule revision, or invented
  override). A clean committed checkout is mandatory for a candidate.
  `--mesh-commit` is only an assertion against that gitlink.
- `upload`: stream the flat archive to both hosts. The pre-provisioned
  `bind-node-apply` validates the entire flat file set, rejects links,
  traversal, duplicates and extra entries, recomputes all artifact hashes
  and sizes, verifies the exact expected release manifest SHA-256, and
  atomically installs an immutable `/opt/bind/releases/<release_id>`.
  Reusing an ID with changed contents or metadata fails. The controller
  compares the entire returned release identity, not just a success code.
- `deploy`: build (or load an existing bundle), recheck the actual Bind
  SHA and Mesh gitlink against HEAD, upload and verify all hosts, preflight
  all hosts, perform the forward-compatible migration once on API, and
  switch one host at a time in inventory order (first is the canary).
  Unqualified, stale, or tampered bytes abort before migrations or starts.
- `rollback`: preflight selected hosts, then restore the recorded previous
  release in reverse inventory order. `--host gateway` or `--host api`
  restricts recovery to a single host; `--release` is an assertion of the
  previous release ID, not a way to activate arbitrary old artifacts.
  Rollback **never** runs down migrations.
- `status`: report the actual link, active units and state, including a
  pending transaction if present. `verify`: require a nonpending state,
  consistent link, verified current artifacts, exact active set and both
  liveness/readiness probes (plus live qualification and executable identity).

By default the CLI uses the repo root as source and emits JSON, including
release identity, per-host results, and failure reason. The staging example
is deliberately marked `fixture: true` and is **rejected before SSH**.
Its private HTTP listener ports are illustrative only: the service owner
must qualify the actual private addresses and ports. The explicit synthetic
mode accepts only local roots under a disposable `/tmp/bind-deploy-test-*`
directory, a fixture supervisor, loopback listeners, and synthetic bundles.
There is no synthetic-to-live conversion.

The intended control-plane usage, **after independent qualification**,
is `build --skip-build` using exact artifacts from the trusted build,
then `deploy --inventory <reviewed-inventory> --bundle-dir <bundle>`.
The build image must be the digest-qualified image from
[infra/build](../build/README.md), not a local image tag or arbitrary binary
set. For real hosts the helper and its `bind_deploy/contract.py` package
must already be provisioned in the root-owned `/opt/bind/bin/` tree;
the controller does not overwrite executable root code over SSH.
SSH uses the reviewed WireGuard addresses, noninteractive authentication
and strict host-key checking. No keys or credentials are supplied by this
tool.

## Live trust boundary — intentionally incomplete until native qualification

The existing unit assertions at `/etc/bind/service-runtime-qualified`
and `/etc/bind/native-tls-qualified` are **not evidence** by themselves.
Neither a plain marker, local fixture, artifact-supplied claim, image tag,
nor an inventory boolean can authorize live activation. In live mode the
node requires independently provisioned, root-owned, nonsymlink,
non-group/world-writable documents and hook under the fixed
`/etc/bind/deploy-qualification/` trust root. The helper never generates
those approvals.

The interface for a future authorized qualification producer is:

- `host.json`: exactly the reviewed `host`, `role`, `slot`, and
  `health_bases` placement (the latter maps exact unit names to actual
  direct private listener bases). Origin slot choice must be consistent
  with committed host state.
- `<manifest_sha256>.json`: `identity` (the full release identity from
  build/upload), `host` (the exact host policy), `image` (immutable
  `ghcr.io/snowdamiz/bind-build@sha256:…`, `bind_sha`, `mesh_commit`,
  `workflow_run` of the actual successful main image workflow, and
  `artifact_attestation_sha256`), and `native_evidence` mapping the
  required check names to SHA-256 evidence file names.
- `evidence/<sha256>.json`: the actual verified evidence documents with
  matching bytes/digests, not mere nonempty paths. The image/artifact
  attestation binds full `identity`, `image`, `image_workflow_run`,
  `workflow` (`.github/workflows/mesh-build-image.yml`), `source_ref`
  (`refs/heads/main`), successful `conclusion` and
  `release_artifacts_verified`. Native documents bind full `identity`,
  `host`, exact `check` and passing `result`. Both require the following
  evidence: `native_tls`, `credential_runtime`, `private_health_metrics`,
  `origin_drain`, `previous_binary_schema_compatibility`, plus
  `loader_lease_drain` on gateway or `worker_jobs_drain` on API.
- `host-gate`: pre-provisioned, executable, trusted native verifier. It
  receives JSON with the action, identity, previous identity (when relevant)
  and host binding and must independently verify the action against real
  runtime, then echo the *exact* request with `verified: true`. It is not
  a generic user command or an echo/always-success stub.

These root-owned documents form the administrative trust anchor, not a
replacement for verifying CI signatures/source/build receipt and actual
runtime results. The independent producer must authenticate the trusted
image workflow's digest and prove that it built the exact release artifacts
with that image/compiler, verify the native release and configured
credentials on the intended host, and install the verified evidence.
The executor validates local trust, bindings and digests; it does not
download CI receipts or assert their authenticity by itself. No trusted
producer, native hook, approved real inventory or qualification documents
are supplied here. **Current health stubs cannot satisfy this contract**.

The `host-gate` actions, all checked on every invocation, are:

| Action | Required real verification |
| --- | --- |
| `preflight` | Review/source/image and runtime evidence, actual host/credentials/listeners, previous release compatibility |
| `migrate-forward-compatible` | Once on API, verify and apply only forward migrations compatible with the previous release(s) |
| `drain-empty` | Before first activation, origin has no routed traffic and is safe to activate |
| `drain` | Remove active origin from Cloudflare traffic, withdraw readiness and confirm completed edge drain; prepare background unit shutdown |
| `drained` | After systemd has stopped all placed units, confirm no origin traffic, released loader lease and completed/handed-off durable worker attempts as applicable |
| `rejoin` | Check native direct TLS, private endpoints, release identity and safely rejoin the origin; provide real qualifying watch samples |

In addition to the hook, the executor requires actual `/readyz == 503`
on a running old origin before SIGTERM (unreachable is accepted only during
recovery with the independently verified drain). The post-stop exact set
must be empty. After the drain, stale qualification marker files are
removed before the symlink is switched and rewritten with the *selected*
verified release identity only, before starting the approved units. Both
markers must match the currently active release exactly on later updates.
The actual running `/proc/<MainPID>/exe` must resolve to the selected release
binary, and is checked through the observation window. There is no force
flag, fallback proxy, or same-port blue/green path.

The external native/TLS/credential/forward-migration/Cloudflare gate and
approval process are a **blocking handoff**, not implemented by the
synthetic fixtures. No operational access, enabling at boot, host
provisioning, credential management, or actual deployment was done here.

## Transaction and failure semantics

1. Hold the coordinator lock for the whole rollout/rollback. All
   controllers also acquire a separate cluster-wide reservation on the API
   node using a live helper process and stdin pipe; release on EOF. Losing
   that reservation is a critical uncertain result, not permission to
   continue. Per-node exclusive `flock` serializes installs, switches,
   inspections and rollback; preflight generations are compared again
   under the mutation lock. A stale actor cannot reuse a past generation.
2. Before stopping anything, verify candidate and current/rollback-target
   hashes and current link/recorded state on every selected host. Enumerate
   all Mesh unit families via systemd, not just inventory entries. Refuse
   unexpected active slots, unplaced shards or roles. Manual rollback may
   restore a stopped/unhealthy current release, never an extra active unit.
3. Persist a pending transaction. Stop **all** old placed units using
   systemd SIGTERM (the existing unit stop/watchdog settings retain their
   authority). Confirm the full set is stopped. Atomically replace the
   single `current` symlink, then start the exact local unit set. No
   partial per-service switch can expose mixed release executables.
4. Require consecutive good readiness/liveness observations and no
   restarts, then watch actual HTTP responses, metrics, stable systemd
   PIDs/restart counts and the exact active set. The live watch is at
   least 300 seconds, checks 5xx above 5% and gateway accept P99 at or above
   one second once ten samples exist, and refuses a live watch with
   insufficient origin samples. HTTP redirects and ambient HTTP proxies
   are not used. Synthetic tests shorten the window.
5. On failure, automatically stop candidate units and re-verify and
   restore the old whole-host link/set, including a new health/watch
   verification. Later hosts are untouched; a previously successful
   canary remains on its verified release if a later host fails. A
   cold-start failure has no healthy prior release and cannot report a
   successful rollback. The fsynced state journal remains pending on
   critical failure/interruption; no subsequent automatic mutation can
   guess at recovery. Inspect `status` and the JSONL audit, then escalate.
   Releases are retained, not pruned automatically.

| Exit | Meaning |
| --- | --- |
| 0 | Successful operation, verified switch where applicable |
| 1 | Refusal/general error before activation (input, qualification, hash, migration or verification) |
| 2 | Deployment failed, previous release restored and verified |
| 3 | Critical: rollback unsuccessful/unavailable, rollback request failed, or mutation/reservation outcome uncertain; page operator |
| 75 | Controller, cluster reservation or node lock busy |

## Evidence and reproducibility

See [deployment rollback gate](../../docs/gates/deploy-rollback.md) for
the scope of the disposable process tests. The test code uses four
generated Python executables, actual loopback HTTP requests, SIGTERM and
a process-supervising fake systemd; it does not use SSH (even a mocked SSH
connection), actual services, a provider, an install, or any credentials.
Run only the scoped regression:

```sh
python3 -B -m unittest discover -s infra/deploy/tests -v
```

The T0.4.5 staging check is **not** a synthetic pass. Only after the founder
and the service/toolchain owners have qualified the real host/runtime and
image lineage can they deploy a known-good staging release, then a
deliberately broken qualifying staging build, and record real current-link,
unit, health, Cloudflare drain, migration and rollback evidence.
