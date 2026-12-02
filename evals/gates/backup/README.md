# ClickHouse backup & restore gate (T0.3.9)

This is the recovery of the gate from Bind [#21](https://github.com/snowdamiz/bind/pull/21), with the historical eight-file tree from `6459afa605a0cd822415079fd8a4e872e797e668` as its starting point. The schema is the original synthetic fixture. See the [gate report](../../../docs/gates/backup.md) for historical results and current qualification status.

Plan §15 requires a full backup, an incremental backup and a full restore of a multi-GB table against the Cloudflare R2 `us` jurisdiction bucket, then the identical gate on OVHcloud US Object Storage if R2 fails. **A MinIO result is only a local compatibility check, never a T0.3.9 live PASS.** An actual R2/OVH run is not part of the recovery.

## What is checked

- Exact image pins (ClickHouse matches the migration and replay gates; MinIO retains the recovered backup fixture pin): ClickHouse `26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`, MinIO `sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0`. A floating tag, different patch version or substitute digest is rejected. Check the cached image IDs, actual container IDs/image IDs, and the exact `SELECT version()` of every ClickHouse node.
- A fresh disposable network, source, and MinIO bucket; loopback-only published ports; a unique run-specific backup prefix (checked empty first). Local MinIO uses a freshly generated password and fixed local endpoints, not ambient MinIO, R2 or S3 configuration. Host-side readiness, ClickHouse queries and streamed payload reads, and signed local MinIO requests use a dedicated direct HTTP agent restricted to the published IPv4 loopback URLs; redirects are rejected and ambient proxy settings do not apply. The remote-write guard and remote S3 transport are unchanged. Docker is explicitly opt-in and must use a local Unix socket or named pipe; the resolved socket is fixed for all Docker commands. Images must already be cached; the runner uses `--pull=never`. No production data or persistent host data directories are mounted.
- Full `BACKUP DATABASE ... TO S3(bind_backup_full)`, then a delta with a synchronous lightweight `DELETE` from the synthetic events baseline and increment, then incremental backup with `base_backup = S3(bind_backup_full)`. Both prefixes must contain objects and bytes. Record the operation IDs, states, durations, object counts/sizes and multipart counters. A multipart claim requires observed create/upload-part events, not an inference from object size.
- Source is destroyed before restores. Restore the standalone full backup and the incremental chain into two **different fresh ClickHouse nodes**; each must have zero user tables before restore. Verify the exact historical schema's source/restore table lists.
- Independent arithmetic fixture oracle for both source and restored images: exact row counts, exact distinct `rec_seq` counts, zero out-of-range/wrong-phase/wrong-project identities (one identity per row in this fixture), no identities matching the phase-2 deletion predicate, exact log body bytes, sentinel hit counts and zero deterministic log body mismatches. With the standard preset the expected counts are 100,000 logs and events in phase 1, and 125,000 logs and 123,914 events in phase 2 after exactly 1,086 deletes. A source and restore that agree on a wrong count cannot pass.
- Stream a SHA-256 fingerprint of **every column** of logs and events in `rec_seq`-ordered, escaped TabSeparated format, counting row lines and bytes; compare source and restore fingerprints for each phase. The historical XOR hashes, typed-slot summaries, per-project counts, rollup sums and distinct-actor aggregate results are also compared. The MV rollup count and bytes must equal the independently expected fixture totals, not merely match an already incorrect source.
- Verify every logical rollup bucket against an independently generated synthetic oracle, for both source phases and both restored databases. The template key is `(project_id, env, service, template_id, event_id, severity, minute)` and the values are merged `sum(record_count)` and `sum(body_bytes)`. The event key is `(project_id, event_id, env, minute)` and the values are `sumMerge(event_count)` and `uniqMerge(distinct_actors)` (the expected actor cardinality is computed from the seeded actor identities). The oracle includes pre-delete event inputs, phase offsets, repeated timestamp cycles and overlapping buckets; it uses bounded memory per UTC minute. The complete ordered TSV streams are compared byte-for-byte, not just by totals or a hash. The receipt includes the fixture epoch anchor, actual and independently expected bucket counts, byte lengths and SHA-256 fingerprints; each source/restore pair must also match these witnesses. Physical part/row counts can legitimately change on MergeTree merges.
- Record full IDs only after successful Docker create responses, with an invocation-specific ownership label in addition to the run ID. Use the recorded IDs (not names) for subsequent operations, including early removal before restore. Before any removal, inspect the exact ID and all ownership labels (and the pinned image for containers). A failed create, failed/mismatched inspect or unconfirmed removal is not permission to remove by name. Cleanup waits for in-flight resource creation on interruption.
- Clean up verified run containers (including anonymous volumes), network and temporary XML files; unconfirmed cleanup prevents success and retains the original failure and cleanup diagnostics in the log. On unconfirmed cleanup, retain the restricted temporary configuration directory for diagnosis; it may contain credentials and must be handled accordingly. `--keep-on-fail` deliberately retains resources for debugging and should not be used for ordinary disposable qualification.

**Scope:** The original single-node MergeTree fixture exercises the backup mechanism, typed slots, text-search results, lightweight-delete visibility and preserved aggregate states (the historical event rollup is populated before the delete). This is not the current production DDL, D22 job scheduling, dirty-rollup repair, replicated Keeper insert-dedup-token preservation, writer fencing, deletion journal or acknowledged-record replay protocol. The identity and MV controls detect duplicate restored rows and double-counted rollups in this fixture; they do not qualify production replay deduplication. MinIO cannot certify R2's S3-specific behavior.

## Offline preflight (no Docker, no real credentials or dependencies)

Node.js 20+ and Git for the runtime provenance. On an ordinary local checkout:

```bash
set -e
node_bin=$(node -p process.execPath)
env -i PATH=/usr/bin:/bin HOME=/nonexistent "$node_bin" --test evals/gates/backup/test.mjs
env -i PATH=/usr/bin:/bin HOME=/nonexistent "$node_bin" evals/gates/backup/run.mjs --target minio --scale standard --dry-run
```

The tests use synthetic counts, payloads, dummy remote configuration, mocked Docker context/resource commands, and mocked HTTP transport. They exercise rejection of source/restore count agreement on bad counts, equal-count duplicates, deleted identities, corrupt payloads, missing payload evidence, MV double counts, 100,000 shifted logical keys in each rollup with unchanged totals, changed key dimensions, redistributed counts/bytes/actor cardinalities, missing/extra/duplicated/truncated bucket rows, phase overlaps and repeated timestamp cycles, nonlocal Docker sockets, wrong image pins, accidental overwrite of evidence, resource-name conflicts, missing create IDs, unconfirmed ownership/removal, creation interrupted during cleanup, and direct loopback HTTP selection under synthetic proxy settings. No Docker or network requests are made; these are not ClickHouse/S3 execution.

## Explicit local disposable verification (a separate authorized run)

On a machine with a local Docker engine and the exact images **already cached**, use a new evidence directory for every attempt. A dry-run never starts containers; execution requires `--allow-local-run`. Do not point `--write-report` at the checked-in historical report.

```bash
set -euo pipefail
evidence=$(mktemp -d "${TMPDIR:-/tmp}/bind-backup-local.XXXXXX")
node evals/gates/backup/run.mjs --target minio --scale standard --allow-local-run \
  --write-report "$evidence/report.md" --write-json "$evidence/result.json" \
  >"$evidence/stdout.json" 2>"$evidence/run.log"
```

Use `--scale smoke` for a smaller check; it may not exercise multipart. Standard is the historical 125k/125k workload prior to deletes. `--scale multi-gb` is for the live qualification, not required for local smoke.

Keep the whole run log, exact command and exit status, result JSON and report as immutable evidence. Requested output files are created exclusively and never overwrite an earlier result, even if two invocations race. The JSON includes Bind HEAD, recorded Mesh gitlink (**Mesh is not executed**), SHA-256 of gate input files, machine, requested image digests and inspected image IDs, full container/network IDs and ownership labels, workload, all four snapshots (including exact logical bucket witnesses and the fixture anchor), operation IDs, S3 telemetry and cleanup receipt. The Markdown includes the JSON SHA-256; stdout emits the same complete JSON. Only successful runtime assertions and confirmed cleanup return zero; failed attempts must retain their failure log rather than treating expected values as measurements. Update the report index only with a reference to actual evidence, not a substitute or fabricated current pass.

## Future live R2 and OVHcloud fallback (founder-authorized only)

Requires founder step T0.4.1 and storage credentials supplied separately via the environment. See [`.env.example`](.env.example). Neither credentials nor live endpoints are needed for local tests. Both `--allow-local-run` and `--allow-remote-write` are required for the live run. Use a dedicated backup test bucket with least-privilege access; the runner writes only under a run-specific prefix and **does not delete remote backup objects**. Keep the live artifacts in a new evidence directory. Configured prefix overrides are parent prefixes, to which the unique run ID is appended.

The R2 endpoint is required to be the `us` jurisdiction host for a qualifying run, with region `auto`, strict 16 MiB part sizing, native copy disabled by default, and checksum enabled. The `R2_DISABLE_CHECKSUM=1` override is an experiment to record if the default fails. Dry-run uses dummy or empty config for preflight; it makes no network requests.

```bash
# After explicit authorization and separate provisioning of R2 test credentials:
evidence=$(mktemp -d "${TMPDIR:-/tmp}/bind-backup-r2.XXXXXX")
node evals/gates/backup/run.mjs --target r2 --scale multi-gb \
  --allow-local-run --allow-remote-write \
  --write-report "$evidence/report.md" --write-json "$evidence/result.json" \
  >"$evidence/stdout.json" 2>"$evidence/run.log"
```

If R2 fails, retain the failure evidence and repeat with `--target ovh` and the OVHcloud US S3 environment configuration, in a different evidence directory. Report the failed R2 evidence alongside the fallback result. The harness reports a live qualification only when the planned endpoint and the multi-GB preset with at least 2 GB of measured full log body bytes and observed multipart are demonstrated together with all restore assertions. Local MinIO, generic S3, non-US and smaller experiments remain pending for actual T0.3.9, regardless of their compatibility result.
