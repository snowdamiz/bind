# Backup gate recovery (T0.3.9)

**Current qualification (2026-12-02): OFFLINE PASS (logical rollup identity correction); fresh hosted MinIO qualification and independent Sol review pending. Live R2 gate NOT RUN.** The [hosted MinIO pass for the previous revision](https://github.com/snowdamiz/bind/actions/runs/46817909706) is not a pass for the corrected comparison. No backup fixture containers were started locally, and no live storage endpoints or credentials were accessed during this correction. No conclusion about the production backup target is justified yet.

## Historical evidence and provenance

- Recovered the eight-file backup gate tree (including this report) from Bind [`6459afa605a0cd822415079fd8a4e872e797e668`](https://github.com/snowdamiz/bind/tree/6459afa605a0cd822415079fd8a4e872e797e668), identical in those paths to [PR #21](https://github.com/snowdamiz/bind/pull/21) at `cf2a0ad5597c0bce968a6e04febf4d73876447ab`.
- The [original report](https://github.com/snowdamiz/bind/blob/6459afa605a0cd822415079fd8a4e872e797e668/docs/gates/backup.md) has SHA-256 `7f5990e61fec99fb4d8bcc01867d51e0f00ce0ff181de861f8f8a808ae2c0fda` and is retained verbatim after the historical boundary below. The historical record identifies the ClickHouse version and image **tag**, not an inspected ClickHouse digest; the recovery does not retrospectively attribute a digest to that execution.
- The original synthetic [schema](../../evals/gates/backup/schema.sql) is byte-identical to the historical blob (SHA-256 `2595b75a775850a75ee13b07bbdd5d015b01d9da5f5a2103eca61441cc271c5e`).

## Recovery verification (offline only)

On Linux 6.1.190 x86_64 with Node.js v26.14.0, checkout base `cb8a5432503a5bc86d33648f74f2c75d41a70872` (then-recorded Mesh gitlink `61f423a8a32eff8ab929df84c10411b17e5ff088`; this is a direct ClickHouse/S3 gate, not a Mesh executable):

```bash
env -i PATH=/usr/bin:/bin HOME=/nonexistent "$(command -v node)" --test evals/gates/backup/test.mjs
for x in evals/gates/backup/*.mjs; do node --check "$x" || exit; done
```

**18/18 focused tests passed, exit 0; all four JavaScript modules plus the test module passed syntax checks.** These tests verified exact current image/version pins, argument and local socket guards, fresh MinIO configuration ignoring ambient credentials, dummy-only remote preflight, redaction, unique prefixes, incomplete-listing rejection, evidence overwrite refusal, independent fixture arithmetic, ordered stream digest and truncation checking, and negative cases for mutually wrong counts, same-count duplicate identities, deleted row resurrection, changed payloads and double-counted rollups. All S3 and Docker-context interactions in these tests are mocked or refused before contact. These observations are not a current storage gate pass.

### PR #21 R1 P2 — resource ownership and loopback transport (offline only)

The cleanup ledger now records full container and network IDs only after successful create responses, with a fresh invocation-specific `bind.run_owner` label in addition to `bind.gate` and `bind.run_id`. The gate uses these IDs for startup, port discovery, early source/restore disposal and final cleanup, checking the recorded ID, all ownership labels and (for containers) the expected image ID before removal. Failed or ambiguous creation does not authorize name-based cleanup. Missing or mismatched inspection and unconfirmed removal fail closed; the gate retains both its original failure and cleanup diagnostics, and leaves the restricted temporary configuration directory on unconfirmed cleanup (it may contain credentials). Cleanup also waits for in-flight create/start operations on interruption. Successful JSON/Markdown receipts include network and container IDs and ownership labels.

Host-side MinIO readiness and signed local S3 operations, ClickHouse ping/SQL, and ordered payload streams use an explicit direct HTTP agent limited to IPv4 loopback endpoints; redirects are rejected, ambient proxy settings are not used, and neither the local-run nor remote-write authorization guard is bypassed. Remote S3 transport is unchanged.

On the same Linux/Node.js v26.14.0 recovery machine, reran the focused commands above: **30/30 tests passed (exit 0), and all seven `.mjs` files passed syntax checks.** The twelve added controls use only synthetic/mock objects: successful ID/label lifecycle and per-invocation uniqueness, failed network/container create and malformed create response, start failure, failed or mismatched inspection before start and cleanup, preservation/redaction of original and cleanup errors, unconfirmed early removal, cleanup waiting for an in-flight creation, explicit resource retention, and direct HTTP/SigV4 transport under synthetic proxy settings (including refusal of redirect/non-loopback destinations). No Docker CLI/daemon, real HTTP requests, credentials or infrastructure were used. This is regression evidence only; the local and live qualification gates remain **NOT RUN**.

## Integration verification (2026-12-02, offline only)

- Integrated PR #21 head `41d3acdef610fd67859387d07c75c9f18541bce4` with live `main` at `aab712f180573ddeb6b3069c210e7307252b2c0d`. Tested merge commit `9e1bc47bfd4df5aa599ccaf3d2a4ee5b13e3c5cd`, recorded Mesh gitlink `f8050490b4c5729505fa6028deaa2dd2607fb789` (not executed). The following documentation correction does not change any gate code, schema, or workflow.
- Machine: macOS Darwin 27.0.0 arm64, Node.js v26.14.0. No Mesh build or test containers were needed. Resolve the actual Node executable before clearing the environment, so the command also works with version-manager shims.

```bash
set -e
node_bin=$(node -p process.execPath)
env -i PATH=/usr/bin:/bin HOME=/nonexistent "$node_bin" --test evals/gates/backup/test.mjs
for x in evals/gates/backup/*.mjs; do "$node_bin" --check "$x"; done
env -i PATH=/usr/bin:/bin HOME=/nonexistent "$node_bin" evals/gates/backup/run.mjs --target minio --scale standard --dry-run
node scripts/check-track-ownership.mjs --base origin/main --head HEAD
git diff --check origin/main...HEAD
shasum -a 256 evals/gates/backup/schema.sql
```

**Offline PASS:** 30/30 tests, all seven `.mjs` syntax checks, dry-run (`configReady=true`, exact image pins, standard workload, neither execution flag set), track ownership (evaluation only), and diff whitespace check passed. The local repository-bootstrap layout commands also passed. The fixture schema SHA-256 remains `2595b75a775850a75ee13b07bbdd5d015b01d9da5f5a2103eca61441cc271c5e`.

**Hosted qualification NOT RUN:** The prior [local-minio](https://github.com/snowdamiz/bind/actions/runs/46740217142/job/142975010347) and [bootstrap](https://github.com/snowdamiz/bind/actions/runs/46740217265/job/142975010324) jobs for `41d3acd` both have zero recorded steps. GitHub check annotations report a billing-related failure before job start. Neither is evidence of a fixture failure or pass. The new revision requires fresh hosted qualification and independent Sol review.

**Local Docker qualification NOT RUN:** Read-only host and Docker metadata showed an approximately 8 GB Docker VM with five running containers, including another ClickHouse qualification, and approximately 7.3 GB of host swap in use. To avoid contention, no image pull, container lifecycle command, or fixture database request was made. The historical MinIO receipt and the earlier offline passes remain intact. Run the hosted `local-minio` job against the integrated revision; its `local-backup-receipt` artifact must contain the actual standard-scale full and incremental restore observations.

## PR #21 R1 P2 — exact logical rollup identity and values (2026-12-02)

The [successful hosted local-minio run 46817909706](https://github.com/snowdamiz/bind/actions/runs/46817909706) was for head `44520b67d35688e7ad49a9d81b4ae615c48ec464`. Independent Sol R1 found that all 100,000 minute-key identities could be shifted with no change to the global or per-project summaries. That run does not qualify the corrected comparison.

The gate now reads both rollups by their complete logical keys, grouping across physical parts and merging the values:

- `template_counts_1m`: project, environment, service, template, event, severity and UTC minute; `sum(record_count)` and `sum(body_bytes)`.
- `event_counts_1m`: project, event, environment and UTC minute; `sumMerge(event_count)` and `uniqMerge(distinct_actors)`.

The expected streams are independently enumerated from the synthetic input numbers, workload and recorded UTC anchor, not derived from the source rollup or restored data. The oracle merges repeated timestamp cycles and overlapping phases, computes actor identity cardinalities and includes the event inputs before the lightweight delete, as required by this historical fixture. Each of the four actual snapshots must exactly match its expected complete, sorted TSV stream byte-for-byte. A mismatch, missing/extra row or incomplete stream aborts the gate. JSON and Markdown include actual and expected bucket counts, byte lengths and SHA-256 fingerprints; source/restore pairs must also match. Physical MergeTree part boundaries are intentionally not compared. Prior count, payload, deletion, S3, image, resource-ownership and cleanup controls remain unchanged.

**Offline receipt:** code commit `d04b59ba68437302c729d254e7fa107f9a4813f4` integrated the requested main `e1bd8002faab550a0f30a6369fc5478d24973550`; during qualification main advanced to `4b44d3dd7d9fa18f5eeaa11a2117a8040ccab648`, so it was integrated without changes to the gate inputs. Exact tested commit `eb63e04bd724b00f8ea848731b44c116caeebe04`, base `4b44d3dd7d9fa18f5eeaa11a2117a8040ccab648`, recorded Mesh gitlink `f8050490b4c5729505fa6028deaa2dd2607fb789` (not executed). Darwin 27.0.0 arm64, Node.js v26.14.0. The documentation-only receipt commit does not change those tested gate inputs.

- Initial shifted-key test against the original comparator exited **1** (comparison returned `true` when the expected result was `false`). In a disposable offline copy of the corrected gate, replacing only `compareSnapshots` or only `compareFixture` with the corresponding function from `44520b6` also made the final focused test exit **1**: expected a `template_counts_1m.buckets` diff but the old comparator returned none. The corrected test independently shifts all 100,000 phase-1 logical rows for each rollup into a disjoint interval with the same row counts, key widths and aggregate values; both the direct stream check and the source/restore or fixture comparisons reject the shift.
- **36/36 tests passed**, exit 0, including all six new focused tests. These cover complete-key SQL grouping and merge functions; unaligned minutes and sentinel bytes; cyclic timestamp and overlapping phase merges (including actor deduplication and pre-delete event inputs); all multi-GB synthetic inputs accounted for; and wrong keys, count/body-byte/actor cardinality redistribution, duplicate/missing/extra/truncated content and missing evidence. The tests use arithmetic, synthetic streams or mocks, not a ClickHouse/S3 execution.
- The offline commands in the integration section above passed on the exact tested commit: all seven JavaScript syntax checks, guarded clean-environment standard dry-run (both execution flags absent, `configReady=true`), evaluation-only track ownership, whitespace check and bootstrap layout. Schema SHA-256 remains `2595b75a775850a75ee13b07bbdd5d015b01d9da5f5a2103eca61441cc271c5e`. Harness SHA-256 `e6aa23b1dff9fe453c6e98a8f205fd1a73516f7fc83c56e6457b840543b2a7b2`; test SHA-256 `eb306ca05c595ae8f9a7cb2ccebdc20692687ab3644ba7060260174708d45dc4`. The fixture schema, exact image pins/config, loopback/S3/resource/runner modules and hosted workflow were verified unchanged from `44520b6`.
- **Local pinned MinIO NOT RUN:** read-only metadata showed the local Docker VM had 8,318,779,392 bytes RAM and four running containers, including concurrent qualification containers, with 7,446.94 MiB host swap in use. No container/image lifecycle command or database request was made.
- **Fresh hosted qualification REQUIRED:** the existing PR workflow must execute the corrected standard-scale gate and publish a new `local-backup-receipt` with both logical bucket witnesses for each of the four snapshots, and confirmed cleanup. The historical and earlier hosted receipts are preserved as prior observations only. This correction does not close T0.3.9 or authorize a live storage run.

## Current disposable qualification command (not executed during integration)

The runner enforces these exact image pins. The ClickHouse pin matches the migration and ClickHouse replay gates on integrated `main`. The MinIO pin is retained from the recovered local backup fixture; `infra/local/compose.yml` is not present on this base.

- ClickHouse: `clickhouse/clickhouse-server:26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`
- MinIO: `cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0`

On a separately authorized **local Docker** machine with these exact images already cached (no pulling by the runner):

```bash
set -euo pipefail
evidence=$(mktemp -d "${TMPDIR:-/tmp}/bind-backup-local.XXXXXX")
node evals/gates/backup/run.mjs --target minio --scale standard --allow-local-run \
  --write-report "$evidence/report.md" --write-json "$evidence/result.json" \
  >"$evidence/stdout.json" 2>"$evidence/run.log"
```

The runner verifies actual inspected image IDs, exact ClickHouse version, previously empty run-specific backup prefix and two independent, empty destination nodes. The source is removed before restoration. For the standard workload, the independently calculated exact row counts are 100,000 logs and 100,000 events for the standalone full backup; 125,000 logs and 123,914 events for the incremental chain (1,086 exact fixture deletes). These are **expected values, not new measured results**. Source and restored snapshots must each independently satisfy row counts, unique identities, membership, log-body length and value, sentinel counts, delete visibility and rollup totals. Sorted all-column payload fingerprints for source and restore must match in both phases. This catches duplicate rows even at unchanged total count, changed values, and MV double counts. The report captures operation IDs, object/byte counts, multipart events and actual container/network IDs and run ownership labels; it is only a successful receipt once checks and resource cleanup succeed.

Keep the immutable JSON, Markdown and run log together with exit status; their recorded revision, Mesh gitlink (not executed), exact gate input hashes and complete JSON SHA-256 identify the observation. The runner refuses to overwrite an existing report or JSON artifact. See the [README](../../evals/gates/backup/README.md) for guarded usage.

The fixture has the historical materialized-view rollup and pre-delete event aggregate states; current dirty-rollup and deletion/replay rules, replicated dedup-token retention, and production recovery remain separate qualifications. The historical report calls `AggregateFunction(uniq, String)` a HyperLogLog state; that is historical wording, not a new algorithm claim. Configured multipart sizing and observed multipart counters do not establish R2's strict multipart or checksum semantics.

**Remaining T0.3.9 check:** founder-authorized live full + incremental backup and full restore of a multi-GB table against R2 `us`; if it fails, keep the failure receipt and repeat against OVHcloud US Object Storage. Do not close the task based on local MinIO (even a current local pass). Actual storage credentials and endpoints must be supplied separately for that future run.

---

## Historical report (verbatim, 2026-11-26)

The following is the original historical report, including its old commands, environment statements and verdict. Its commands are archival only; use the guarded, non-overwriting commands above for any new run.

# Backup Gate Report (T0.3.9)

- **Verdict:** LOCAL PASS (disposable MinIO) / LIVE GATE PENDING (Cloudflare R2 `us` jurisdiction endpoint not provisioned yet; T0.4.1 required)
- **Plan references:** `docs/plan/15-reliability-operations.md` (§15 Backups, restore drills and recovery objectives) and `docs/plan/21-task-breakdown.md` (§21 T0.3.9 Backup gate)
- **Run ID:** `20261126T195814Z-1dbe39`
- **Timestamp (UTC):** 2026-11-26T19:58:14.108Z
- **Command:** `node evals/gates/backup/run.mjs --target minio --scale standard --write-report docs/gates/backup.md`

## Target Matrix

| Target | Purpose | Status |
| --- | --- | --- |
| Disposable local MinIO (`--target minio`) | Offline reproducible harness verification | **PASS** |
| Cloudflare R2 `us` jurisdiction (`--target r2`) | Primary production backup store (§15) | **NOT RUN (missing live R2 credentials / bucket — founder step T0.4.1)** |
| OVHcloud US Object Storage (`--target ovh`) | Fallback backup store at $8.11/TB-month if R2 fails (§15, T0.3.9) | **NOT RUN (fallback only if R2 fails; missing live OVHcloud US Object Storage credentials)** |

## Machine & Pinned Versions

| Field | Value |
| --- | --- |
| Host OS / Arch | darwin 27.0.0 (arm64) |
| CPU / Memory | 15 x Apple M5 Pro, 48 GiB RAM |
| Docker Engine | 29.8.2 |
| Node.js | v26.13.1 |
| ClickHouse pinned line | `26.3` LTS (`clickhouse/clickhouse-server:26.3.72.6`) |
| ClickHouse source / target version | `26.3.72.6` / `26.3.72.6` |
| S3 target | Local disposable MinIO (S3-compatible) (`http://bind-backup-minio-20261126t195814z-1dbe39:9000/backups/backup-gate/20261126T195814Z-1dbe39`, region `us-east-1`) |
| MinIO pinned image | `cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0` |
| S3 backup settings | `allow_s3_native_copy=false`, `s3_strict_upload_part_size=5242880`, `s3_max_single_part_upload_size=5242880`, `s3_disable_checksum=0`, `s3_check_objects_after_upload=1` |

## Workload & Backup/Restore Telemetry

| Step | Status | Duration | Files / S3 Objects | Stored / Read Bytes | Max S3 Object / Multipart |
| --- | --- | ---: | ---: | ---: | ---: |
| Phase 1 seed (`logs=100,000`, `events=100,000`, `payload=256B`) | OK | 3911 ms | — | — | — |
| Full backup (`BACKUP DATABASE ... TO S3(bind_backup_full)`) | `BACKUP_CREATED` | 2882 ms | 475 / 198 | 43.26 MiB (45,359,360 B) | 21.30 MiB (MPU=2, parts=3) |
| Phase 2 delta (`logs=+25,000`, `events=+25,000`, lightweight `DELETE` removed 1,086 rows) | OK | 1749 ms | — | — | — |
| Incremental backup (`base_backup = S3(bind_backup_full)`) | `BACKUP_CREATED` | 2348 ms | 878 / 112 | 11.00 MiB (11,534,789 B) | 3.60 MiB (MPU=0, parts=0) |
| Standalone full restore into empty target node (`<db>_full`) | `RESTORED` | 2277 ms | 470 read | 43.29 MiB (45,388,963 B) | — |
| Incremental chain restore into empty target node (`<db>`) | `RESTORED` | 2352 ms | 868 read | 54.17 MiB (56,797,762 B) | — |

## Exact Row-Count & Content Verification

### 1. Standalone Full Backup Restore (Phase 1 Baseline)

| Table / Metric | Source (Phase 1) | Restored (`_full` on empty node) | Match |
| --- | ---: | ---: | --- |
| `logs` rows | 100,000 | 100,000 | EXACT |
| `logs` XOR content hash (`cityHash64`) | `5984293853092415519` | `5984293853092415519` | EXACT |
| `logs` `text` index hits (Alpha / Beta) | 10000 / 0 | 10000 / 0 | EXACT |
| `events` rows | 100,000 | 100,000 | EXACT |
| `events` XOR content hash (`cityHash64`) | `13107882672782637528` | `13107882672782637528` | EXACT |
| `template_counts_1m` MV sum (`record_count`) | 100,000 | 100,000 | EXACT |
| `event_counts_1m` merged count / `uniqMerge(actor)` | 100,000 / 500 | 100,000 / 500 | EXACT |

### 2. Incremental Backup Chain Restore (Phase 1 + Phase 2 Delta + Lightweight Delete)

| Table / Metric | Source (Phase 2) | Restored (empty target node) | Match |
| --- | ---: | ---: | --- |
| `logs` rows | 125,000 | 125,000 | EXACT |
| `logs` `rec_seq` range | 1..125000 | 1..125000 | EXACT |
| `logs` XOR content hash (`cityHash64`) | `7508565314670153991` | `7508565314670153991` | EXACT |
| `logs` `text` index hits (Alpha / Beta) | 10000 / 2500 | 10000 / 2500 | EXACT |
| `events` rows (after 1,086 lightweight-deleted rows) | 123,914 | 123,914 | EXACT |
| `events` slot sums (`sum(i01)` / `sum(f01)` / `b01=true`) | 309844572 / 6189565.8 / 61956 | 309844572 / 6189565.8 / 61956 | EXACT |
| `events` XOR content hash (`cityHash64`) | `5700826268421816345` | `5700826268421816345` | EXACT |
| `template_counts_1m` MV sum (`record_count` / `body_bytes`) | 125,000 / 37,172,500 | 125,000 / 37,172,500 | EXACT |
| `event_counts_1m` merged count / `uniqMerge(actor)` | 125,000 / 500 | 125,000 / 500 | EXACT |

### 3. Additional Assertions

- Empty target node verified before restore (`system.tables` count = 0): **PASS**
- ClickHouse `26.3` LTS version pin verified on both source and target nodes: **PASS**
- Equal-size multipart upload path exercised (`S3CreateMultipartUpload > 0`): **YES**
- Lightweight `DELETE` mask preserved across incremental backup + restore: **PASS** (1,086 rows remained deleted)
- Materialized View (`template_counts_1m_mv`) did not double-count on `RESTORE`: **PASS** (125,000 == 125,000)
- HyperLogLog aggregate states (`AggregateFunction(uniq, String)` in `event_counts_1m`) survived backup + restore: **PASS**

## Limitations & Missing Live Endpoint Disclosure

- **Live Cloudflare R2 (`us` jurisdiction) endpoint not tested yet:** No Cloudflare R2 account, `us`-jurisdiction `backups` bucket, or API credentials exist in this environment (founder step **T0.4.1**). Local MinIO validates ClickHouse `26.3.72.6` `BACKUP ... TO S3` / `base_backup` / `RESTORE ... FROM S3`, named collections, strict multipart upload sizing, lightweight-delete masks, `text` index preservation, MV non-duplication, and HLL rollup restoration, **but MinIO cannot certify Cloudflare R2 S3 API quirks** (no tagging/versioning/object lock, composite checksum behavior, 1 write/s per key limit, strict equal-size multipart enforcement).
- **Live OVHcloud US Object Storage fallback not tested yet:** No OVHcloud US S3 endpoint/credentials exist in this environment. Per §15 and T0.3.9, if the live R2 multi-GB run fails, repeat the exact harness with `--target ovh` and record the outcome here.
- **Multi-GB scale pending live run:** This local disposable run used the `standard` scale preset to complete deterministically on a developer workstation. Before closing T0.3.9 and entering Private Beta (§15), run `--scale multi-gb` against the live R2 `us` bucket (and OVHcloud fallback if R2 fails).
- **Single-node `MergeTree` vs production `ReplicatedMergeTree`:** Local disposable verification uses single-node `MergeTree` / `SummingMergeTree` / `AggregatingMergeTree` per §6 ("A single-node ClickHouse container runs the same DDL (A5)"). Production multi-replica Keeper/replication behavior is covered during staging setup (E0.4) and quarterly restore drills (§15).

## How to Run Against Live R2 or OVHcloud Fallback

See `evals/gates/backup/README.md` and `evals/gates/backup/.env.example` for all configuration variables.

```bash
# 1. Local disposable MinIO verification (no credentials, fully offline):
node evals/gates/backup/run.mjs --target minio --scale standard --write-report docs/gates/backup.md

# 2. Live Cloudflare R2 (us jurisdiction, multi-GB scale per §15):
#    Export R2_ACCOUNT_ID, R2_BUCKET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY first.
node evals/gates/backup/run.mjs --target r2 --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md
#    If R2 rejects default AWS SDK checksums, retry with R2_DISABLE_CHECKSUM=1.

# 3. Fallback: Live OVHcloud US Object Storage ($8.11/TB-month per §15, T0.3.9):
#    Export OVH_S3_ENDPOINT, OVH_S3_REGION, OVH_S3_BUCKET, OVH_S3_ACCESS_KEY_ID, OVH_S3_SECRET_ACCESS_KEY first.
node evals/gates/backup/run.mjs --target ovh --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md
```
