# Bind Deploy (`infra/deploy/`)

Implements task **T0.4.5** from `docs/plan/21-task-breakdown.md` per section 15 (`docs/plan/15-reliability-operations.md`) and section 14 (`docs/plan/14-privacy-security-compliance.md`).

## Scope

`infra/deploy/` owns the release packaging, upload, host-serialized installation, systemd unit switching, health/SLO verification watch, and automatic/manual rollback tooling:

- `bind-deploy` — control-plane CLI (`build`, `upload`, `deploy`, `rollback`, `status`, `verify`)
- `bind-node-apply` — self-contained zero-dependency Python 3 executor synced to each host (`/opt/bind/bin/bind-node-apply`) that enforces node-local serialization and performs atomic install, systemd switching, watch checks, rollback, and audit logging
- `bind_deploy/` — control-plane modules (`config.py`, `release.py`, `transport.py`, `orchestrator.py`, `cli.py`)
- `systemd/` — reference systemd unit contracts (`bind-gateway@.service`, `bind-api@.service`, `bind-loader@.service`, `bind-worker.service`, `bind-worker-sandbox.service`)
- `config/staging.example.json` — example two-server staging inventory (no real hostnames, IPs, or secrets)
- `tests/` — disposable process-supervising fake systemd environment and end-to-end test suite

Explicitly **outside scope** of `infra/deploy/`:
- Built service binaries under `.build/bin/` (produced by the build toolchain / CI jobs)
- Reverse proxy (Envoy) routing and upstream configuration (owned by T0.4.3 / T1.3.3)
- Host provisioning, WireGuard, disk encryption, and encrypted systemd credentials (owned by T0.4.2–T0.4.4)

## How it implements section 15

1. **Release build & manifest (`build`)**
   - Builds the configured binaries or packages pre-built assets from `.build/bin` with `--skip-build`. The staging inventory includes `github-tarball-extractor` alongside `gateway`, `loader`, `api`, and `worker`. `scripts/build-services` writes all five to `BIND_BIN_DIR` when the deploy CLI supplies it.
   - Records `release_id`, `git_sha`, `mesh_commit` (from `--mesh-commit`, `vendor/mesh` submodule, or `docs/mesh-pin.md`), target triple (`x86_64-unknown-linux-gnu`), `SHA256SUMS`, `release.json`, and a deterministic flat `.tar.gz` archive.
2. **Upload & host-side verification (`upload`)**
   - Streams the release archive to each target host (`ssh` or `local` transport) under the node-local lock.
   - Extracts safely into a temporary staging directory (rejecting absolute paths, `..`, symlinks, and non-regular files), verifies every binary against both `SHA256SUMS` and `release.json`, `fsync`s, and atomically installs `/opt/bind/releases/<release_id>/`.
   - Aborts before running migrations or switching any host if any host fails upload or hash verification.
3. **Forward-only database migrations**
   - Runs once per deploy after uploads verify and before switching the first host (`migrations.mode`: `none`, `local`, or `host`).
   - Never runs down migrations on rollback (§15).
4. **Node-local serialization**
   - Every mutating node action (`install`, `apply`, `rollback`) acquires an exclusive POSIX lock (`fcntl.flock`) on `<root_dir>/state/deploy.lock` and writes lock-holder metadata to `deploy.lock.info`.
   - Concurrent deploys targeting the same node serialize cleanly or fail with exit code `75` (`LOCK_BUSY`) if `--lock-timeout` expires.
5. **Canary-first sequential rollout & systemd unit switching**
   - Rolls out one host at a time in inventory order (`hosts[0]` is always the canary host).
   - **`dual_slot` (`gateway`, `api`)**: updates the idle slot symlink (`/opt/bind/slots/<svc>-{a|b}`), runs `systemctl reset-failed` + `systemctl start bind-<svc>@<idle>.service`, verifies `ActiveState=active`, zero restarts, `/healthz` == 200, and `/readyz` == 200, then drains the old slot with `systemctl stop` (`SIGTERM`, `TimeoutStopSec=30`).
   - **`stop_start` (`loader@<shard>`, `worker`, `worker-sandbox`)**: stops the unit (`SIGTERM` so `loader` finishes its load unit and releases its shard lease and `worker` stops claiming jobs), atomically flips `/opt/bind/slots/<svc>`, starts the unit, and verifies `ActiveState=active`, zero restarts, `/healthz` == 200, and `/readyz` == 200.
6. **Host watch window & automatic rollback**
   - Watches all switched units on the host for `watch.seconds` (default `300s` = 5 minutes per §15):
     - Systemd `ActiveState == active`, `NRestarts` delta `<= max_restarts` (`0`), and stable `MainPID`
     - `GET /healthz` == 200 and `GET /readyz` == 200 (loopback direct, bypassing proxy env vars)
     - Prometheus `GET /metrics`: 5xx error rate (`<= 5%`) and accept latency P99 (`<= 1.0s`) computed over deltas from post-readiness baseline
   - Any failure during readiness or watch automatically rolls back **every** service switched on that host in reverse order (verifying previous release SHA-256 hashes first), verifies post-rollback health, appends a structured JSONL audit record to `<root_dir>/state/deploy-log.jsonl`, and stops the rollout so remaining hosts are untouched.
7. **Exit codes**
   - `0`: Succeeded and verified
   - `1`: General error (invalid config, build error, upload/hash mismatch, migration failure, verify failure)
   - `2`: Deploy failed and automatically rolled back cleanly (verified healthy on previous release)
   - `3`: **CRITICAL** — deploy failed and rollback verification also failed (pages on-call per §15)
   - `75`: `LOCK_BUSY` — node-local deploy lock held past timeout

## Usage

```bash
# Build/package pre-built assets from .build/bin
infra/deploy/bind-deploy build \
  --inventory infra/deploy/config/staging.example.json \
  --release-id v0.1.0 \
  --skip-build

# Full deploy (build -> upload & verify -> migrate -> canary rollout -> watch -> auto-rollback)
infra/deploy/bind-deploy deploy \
  --inventory /path/to/staging.json \
  --build-cmd "./scripts/build-services"

# Manual / Tier-1 runbook rollback (no down migrations)
infra/deploy/bind-deploy rollback --inventory /path/to/staging.json

# Inspect and verify live hosts (hashes, symlinks, systemd state, /healthz, /readyz)
infra/deploy/bind-deploy status --inventory /path/to/staging.json
infra/deploy/bind-deploy verify --inventory /path/to/staging.json
```

## Verification: Test Proof vs. Staging Acceptance

These two verification levels are intentionally separated:

- **Test proof (completed locally in disposable environment)**:
  Run:
  ```bash
  python3 -m unittest discover -s infra/deploy/tests -v
  ```
  Exercises all deploy phases against disposable fake-systemd hosts running real loopback HTTP processes and a mock SSH transport: cold start, rolling dual-slot upgrade with SIGTERM drain ordering, canary-first multi-host ordering, boot-crash rollback, `/readyz` failure multi-service rollback, mid-watch crash rollback, 5xx error-rate rollback, P99 latency rollback, manual rollback without down migrations, concurrent deploy serialization (`flock`) and `LOCK_BUSY` timeout, tampered tarball & path-traversal rejection, failed migration abort, rollback-failure exit code `3`, and release pruning.

- **Staging acceptance (not yet run — blocked on external staging infrastructure)**:
  Per T0.4.5 ("A deliberately broken build rolls back by itself on staging"), final staging acceptance requires:
  1. Provisioned staging servers and WireGuard SSH access (T0.4.1–T0.4.3)
  2. Installed systemd units and encrypted systemd credentials (T0.4.3–T0.4.4)
  3. Built Linux `x86_64` Mesh binaries under `.build/bin/` (T0.1.3 / T0.1.5)
  Once those prerequisites exist, run `infra/deploy/bind-deploy deploy` with a known-good release followed by a deliberately broken release against staging and record the rollback audit output from `/opt/bind/state/deploy-log.jsonl`.
