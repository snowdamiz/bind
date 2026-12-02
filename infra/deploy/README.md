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
must qualify the actual private addresses and ports. The disposable fixture
uses a separate entrypoint,
`tests/bind-node-fixture`, with a canonical temporary root
(`/tmp/bind-deploy-test-*/{gateway,api}`, resolved on the test host),
a local fixture supervisor, loopback listeners, and synthetic bundles.
Never install the fixture entrypoint or test directory on a host.
The privileged `bind-node-apply` has no `--synthetic-test` or
`--root-dir` option and always selects the fixed live root and systemd
driver. There is no synthetic-to-live conversion.

The intended control-plane usage, **after independent qualification**,
is `build --skip-build` using exact artifacts from the trusted build,
then `deploy --inventory <reviewed-inventory> --bundle-dir <bundle>`.
The build image must be the digest-qualified image from
[infra/build](../build/README.md), not a local image tag or arbitrary binary
set. For real hosts the live helper and its `bind_deploy/`
implementation package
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
  `artifact_attestation_sha256`), `release_tag` (`ref`, `workflow_run`,
  `attestation_sha256`), and `native_evidence` mapping the
  required check names to SHA-256 evidence file names.
- `evidence/<sha256>.json`: the actual verified evidence documents with
  matching bytes/digests, not mere nonempty paths. The image/artifact
  attestation binds full `identity`, `image`, `image_workflow_run`,
  `workflow` (`.github/workflows/mesh-build-image.yml`), `source_ref`
  (`refs/heads/main`), successful `conclusion` and
  `release_artifacts_verified`. A separate release-tag attestation must
  bind `repository: snowdamiz/bind`, the same full `identity`, the concrete
  `source_ref` under `refs/tags/`, `tag_target_sha` equal to the Bind SHA,
  `tag_authorized: true`, a successful `release_workflow_run` distinct
  from the main-image run, `built_from_tag: true`,
  `release_artifacts_verified: true`, the immutable `image` and its
  `image_attestation_sha256`. A main-image run is not release authorization.
  Native documents bind full `identity`,
  `host`, exact `check` and passing `result`. Both require the following
  evidence: `native_tls`, `credential_runtime`, `private_health_metrics`,
  `origin_drain`, `previous_binary_schema_compatibility`, plus
  `loader_lease_drain` on gateway or `worker_jobs_drain` on API.
- `host-gate`: pre-provisioned, executable, trusted native verifier. It
  receives JSON with the action, identity, previous identity (when relevant)
  and host binding. Effectful actions also receive the durable admission
  and exact individually admitted `effect` record; the hook must
  independently verify the current fence and effect authorization, and
  actual runtime, then echo the *exact* request with `verified: true`.
  The echo is an observation, not permission for a next effect. The preflight action
  is strictly observational. Migration additionally returns the exact
  committed receipt described below. It is not
  a generic user command or an echo/always-success stub.

These root-owned documents form the administrative trust anchor, not a
replacement for verifying CI signatures/source/build receipt and actual
runtime results. The independent producer must authenticate the trusted
image workflow's digest, independently authenticate the authorized release
tag and successful tag CI build (including exact tag target, reviewed source
and artifact hashes), prove that the tagged build used that image/compiler,
verify the native release and configured
credentials on the intended host, and install the verified evidence.
The executor validates local trust, bindings and digests; it does not
download CI receipts or assert their authenticity by itself. No trusted
producer, native hook, approved real inventory or qualification documents
are supplied here. **Current health stubs cannot satisfy this contract**.

The `host-gate` actions, all checked on every invocation, are:

| Action | Required real verification |
| --- | --- |
| `preflight` | Review/source/tag authorization, tag CI artifact and main-image evidence, actual host/credentials/listeners, previous release compatibility |
| `migrate-forward-compatible` | Once on API under durable admission, verify and apply only forward migrations compatible with the exact candidate and **both** active host releases; return the committed ledger receipt |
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

## Durable cluster authority and migration receipts (required; unavailable here)

The root-owned, independently provisioned `cluster.json` and executable
`cluster-authority` under the same qualification root are mandatory at
the **node** for install, migrate, apply and rollback. Missing/unusable
authority is a refusal; there is no local-file or SSH-pipe fallback.
`cluster.json` contains `cluster_id`, `cluster_incarnation` and
`node_incarnations` (exactly gateway and API). The authority must
authenticate the actual controller and node incarnation independently of
caller-supplied JSON, including on a rebuilt/replaced host, and bind the
trusted host placements. IDs in receipts are correlation handles, **not**
proof of authentication or bearer credentials.

The adapter is a wire contract, not a supplied distributed lock. It takes
one JSON request on stdin and returns one JSON object. The adapter must
provide all of the following against a durable, linearizable authority
shared by the two hosts:

| Request action | Required authority semantics |
| --- | --- |
| `acquire` | Atomically reserve the current cluster incarnation, with a unique reservation ID and monotonically increasing fence; bind the exact rollout plan (operation, both placements, ordered target roles, full release identity or previous-release assertion). Refuse overlap and any unresolved admission. Return the exact request, `verified: true`, and `reservation: {cluster, reservation_id, fence, plan}`. A busy reply binds the exact request and `code: LOCK_BUSY`. |
| `renew` | Renew only the authenticated current holder using the authority's clock. The API holder requests renewal every five seconds while its controller stream is open. |
| `admit` | Bind the exact reservation, trusted host, operation and scope, including manifest, generation, active snapshot and migration receipt where applicable. Atomically open **one** durable in-flight admission before any local effect; return exact request, `admission_id` and `verified: true`. Independently verify actual host/cluster state and enforce reserved plan order (install both, migrate once, then sequential apply; or the selected rollback order); never trust the coordinator's snapshot alone. |
| `check` | Verify the current reservation **and** exact admitted operation and observed step, including target, identity, host state and/or receipt. Return the exact request and `verified: true`. |
| `begin-effect` | Atomically admit the next individual effect under the exact admission, binding its monotonic sequence, step and full details. Require all prior individual effects durably terminal and state reconciled, including for compensation within the **same** admission. Return `{request, effect_id, verified: true}` with a unique effect ID. |
| `settle-effect` | Independently reconcile the exact individual effect and commit terminal success or failure, including the observed actual state, fencing/draining every possible later completion and confirming no further manifestation of that effect is possible. A process exit, timeout, failed reply or echo is not this proof. Return the exact request and `verified: true` with the terminal settlement described below; otherwise keep the effect unresolved and deny further steps. |
| `activation` | Verify the admitted switch, selected/old/target identities and current schema compatibility (also on rollback), at preparation and again at the real activation boundary. Return exact request, `verified: true`, `schema`, `active_snapshot`, and `compatible` described below. |
| `settle` | Durably commit the exact independently reconciled terminal operation result, including the complete effect count and exact last settlement (null for zero effects), verifying the whole recorded effect chain. For migration, verify the database ledger commit and persist its full receipt before acknowledging. Do not clear unresolved work on an uncertain or interrupted action. |
| `release` | Close the reservation to new effects; confirm retirement only with **no** unresolved admitted operations. A controller disconnect is not evidence that its node actions terminated. |

Renew, check, settle and release return `{request, verified: true}` only
after the named operation is confirmed. The admission pins the fence until
terminal settlement, even if the controller, holder process, host or
authority fails mid-systemd command, migration, or edge drain. Loss or
expiry invalidates further steps; it does **not** free the fence for a
successor. In particular, a check before an OS effect is not itself a
distributed fencing algorithm. The provider must refuse reassignment,
including cluster/host incarnation changes, until all admitted effects are
proved terminal or inaccessible under the old incarnation and state is
reconciled. A reboot, expiry, lost response or EOF must not be treated as
completion. Native gate operations must also bind the admission and satisfy
these fencing/settlement obligations. There is no force/takeover flag.
Local `flock` and state generations only serialize and compare one host's
observed state; they are not cluster authority.

Each mutating step has an individually admitted effect record whose request
is `{admission, sequence, step, details}`. For the native hook, `details`
contains the whole `hook_request` (before attaching the effect record).
The effect record is `{request, effect_id, verified: true}`. The node sends
`settle-effect` with `{admission, effect, observation}`. `observation` is
either `{kind: "returned", result}` (a locally validated reply / completed
local action) or `{kind: "unconfirmed"}` (including timeout, nonzero exit,
malformed or unbound reply). A returned result is not authoritative on
its own. The adapter must durably return `{request, verified: true,
settlement: {effect, outcome, result, terminal_evidence_sha256}}` only
after independent reconciliation of that exact effect. `outcome` is
`succeeded` or `failed`; the evidence digest identifies the durable proof
of terminality and reconciled state. Successful migration returns its exact
committed receipt as `result`; other successful effects and confirmed
failures return null. A confirmed failure permits the recovery decision,
not automatic authorization of its next action: each compensating step
requires a fresh admission of its own under the same operation. A timeout
can be reconciled as confirmed success without repeating the hook, or as
confirmed failure without risking a late completion. Without a verified
terminal receipt, the executor latches uncertainty, leaves the journal
and admission unresolved, and does not drain, switch, rejoin, or recover
further, even under the still-current reservation.

The independent authority must account for asynchronous systemd jobs,
native operations and external edge/database work, not just the local
subprocess lifetime. It must authenticate callers and reconcile actual
effects by the exact admission and effect record. A local journal or link
write failure also freezes the operation rather than guessing what was
made durable. Even terminal failure of one effect is not proof of a
settled rollout; the outer operation cannot retire until its resulting
state, ledger and any recovery are independently verified. The actual
durable effect ledger, terminal evidence producer and reconciliation
implementation are not provided by this consumer or the contract double.

The API migration request includes the exact `cluster_snapshot` of both
hosts (generation, current and previous full release identities and
placement) and target release identity. The adapter verifies the snapshot
against its authoritative state and actual observations. The native
migration hook must apply the planned forward-only migration set and
record the actual transaction/ledger result, including a no-op committed
receipt when no schema change is needed. It returns `receipt` with:

- `reservation`, `identity`, `snapshot` exactly as admitted;
- `schema_commit`, `migration_set_sha256`, `ledger_receipt_sha256`;
- `compatible: {candidate: identity, gateway: snapshot.gateway.current,
  api: snapshot.api.current}` (null for a truly empty host).

The node validates this receipt, checks the committed migration with the
authority, and durably settles it before the controller can receive
success. The controller transports the same receipt to **both** host
apply requests; a direct apply with no or inconsistent receipt refuses
before mutation. At activation the node requires an independent permit
from the current authority binding the exact admission and actual current
schema. `schema` contains the three commit fields above, equal to the
migration receipt for apply. `active_snapshot` identifies both hosts'
current committed states, including any already-settled preceding host
switch. `compatible` binds candidate and both current identities. The
node rejects unrelated state transitions or a different commit/compatibility
set; reevaluate the selected old release before automatic restoration.
Manual rollback has no new migration receipt: the authority must prove
that its exact recorded previous target and all still-active release
identities are compatible with the current committed schema. Rollback
never runs a down migration.

No durable authority adapter, authenticated host/incarnation registry,
migration-ledger producer, or recovery/reconciliation procedure is supplied
here. They are blocking dependencies for *any* live mutation. The
in-memory contract double in tests is only a consumer-contract check;
it establishes neither distributed durability nor host/edge fencing.

## Transaction and failure semantics

1. Hold the local coordinator lock for the whole rollout/rollback.
   API's helper acquires and renews the durable cluster reservation; the
   stdin pipe requests retirement on EOF but never proves settlement.
   Every mutating node request must obtain durable admission and confirm
   current authority before effects; losing it stops further mutation,
   including compensating rollback. Pending journals name their admission.
   Per-node exclusive `flock` serializes installs, switches, inspections
   and rollback; preflight generations are compared under the mutation
   lock. Read-only status/verify remain available for local diagnosis;
   they do not establish that the cluster admission settled.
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
   least 300 seconds. Gateway checks each planned HTTP ingest route,
   `/v1/batch` and `/otlp/v1/logs`, not generic totals or health/config
   traffic. The native exporter must supply
   `bind_http_requests_total{service="gateway",route="<route>",status="..."}`
   and `bind_accept_latency_seconds_bucket{service="gateway",route="<route>",le="..."}`
   with stable explicit counter series (including 200 and 500), cumulative
   finite nonnegative integral counts, and one-second and +Inf boundaries.
   Accept latency counts successful 200s from request to acceptance;
   +Inf must match that route's 200 counter. Every adjacent sample delta
   must also form a cumulative histogram with +Inf equal to the delta
   in successful requests; validity against the initial baseline alone
   is insufficient. Check 5xx above 5% and gateway
   accept P99 at or above one second once ten scoped samples exist; refuse
   insufficient, missing, reset, inconsistent or wrong-service series.
   API uses its own `service="api"` versioned application route/status
   series, not health or ingest. Native exporter evidence must establish
   instrumentation and real workload collection; current health stubs
   cannot qualify. HTTP redirects and ambient HTTP proxies are not used.
   Synthetic tests shorten the window and retain their separate metrics.
5. On confirmed failure with current durable admission and no unresolved
   individual effect, automatically stop candidate units and re-verify and
   restore the old whole-host link/set, including a new health/watch
   verification. Later hosts are untouched; a previously successful
   canary remains on its verified release if a later host fails. A
   cold-start failure has no healthy prior release and cannot report a
   successful rollback. The fsynced state journal stays pending if
   interrupted before local commit. If settlement acknowledgement is lost
   after local commit, the committed state retains the admission correlation.
   In either case the durable admission remains unresolved until independently
   reconciled; no local status output proves cluster settlement. No subsequent automatic
   mutation can guess at recovery. Inspect `status` and the JSONL audit,
   then escalate.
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
