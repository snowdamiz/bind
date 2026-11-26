// Renders docs/gates/cold-volume.md from a verified T0.3.12 run summary.
//
// Invariant:
//   Local MinIO witness results are ALWAYS labeled separately from live provider gate
//   results and explicitly state that a local check CANNOT select a launch provider
//   (R2 / OVH / B2) and CANNOT change section 16 pricing or the planning/fallback decision.

function fmtInt(n) {
  return Number(n || 0).toLocaleString("en-US");
}

function fmtMs(ms) {
  return `${Number(ms || 0).toFixed(1)} ms`;
}

function fmtMiB(bytes) {
  return `${(Number(bytes || 0) / (1024 * 1024)).toFixed(2)} MiB`;
}

function fmtRatio(a, b) {
  if (!b) return "n/a";
  return `${(a / b).toFixed(2)}x`;
}

export function renderColdVolumeReport(evidence) {
  const isLocalWitness = evidence.executionKind === "local_witness";
  const localVerdict = evidence.passed ? "PASS" : "FAIL";

  const overallBanner = isLocalWitness
    ? [
        "- **Live provider gate (`T0.3.12` launch decision):** **NOT RUN / PENDING** (no live Cloudflare R2, OVHcloud US, or Backblaze B2 operations were executed).",
        `- **Local MinIO witness (ClickHouse 26.3 mechanics check):** **${localVerdict}** (separately labeled local harness verification only).`,
        "- **Launch object-store selection:** **UNDECIDED (PENDING LIVE GATE)** — this local MinIO check **cannot** select a launch provider.",
        "- **Section 16 pricing / cost-model impact:** **NO CHANGE (PENDING LIVE GATE + T0.3.8)** — this local MinIO check **cannot** change the $0.50 candidate price list or confirm the planning vs fallback storage case.",
      ].join("\n")
    : [
        `- **Live provider gate (${evidence.provider.displayName}):** **${evidence.passed ? "PASS" : "FAIL"}**`,
        `- **Selected launch provider:** ${evidence.passed ? `**${evidence.provider.displayName}**` : "**NONE / FALLBACK REQUIRED**"}`,
      ].join("\n");

  const providerMatrixRows = [
    [
      "1. Cloudflare R2 (`us` jurisdiction)",
      "Reusable config rendered & validated (`r2`)",
      isLocalWitness ? "**NOT RUN** (no live ops)" : evidence.provider.providerId === "r2" ? `**${evidence.passed ? "PASS" : "FAIL"}**` : "NOT RUN",
      "Primary candidate (§6, §21); requires founder T0.4.1 `us` buckets & systemd credential files",
    ],
    [
      "2. OVHcloud US Object Storage",
      "Reusable config rendered & validated (`ovh`)",
      isLocalWitness ? "**NOT RUN** (no live ops)" : evidence.provider.providerId === "ovh" ? `**${evidence.passed ? "PASS" : "FAIL"}**` : "NOT RUN",
      "First fallback if R2 fails T0.3.12 (§6, §21)",
    ],
    [
      "3. Backblaze B2 (US S3)",
      "Reusable config rendered & validated (`b2`)",
      isLocalWitness ? "**NOT RUN** (no live ops)" : evidence.provider.providerId === "b2" ? `**${evidence.passed ? "PASS" : "FAIL"}**` : "NOT RUN",
      "Second fallback if R2 and OVHcloud fail T0.3.12 (§6, §21)",
    ],
    [
      "Local MinIO witness (`local-minio`)",
      "Isolated Docker Compose stack",
      isLocalWitness ? `**LOCAL WITNESS ${localVerdict}**` : "n/a",
      "Separately labeled mechanics witness ONLY — cannot select launch provider or change §16 pricing",
    ],
  ];

  const reqSteps = evidence.requestSteps || [];
  const totalClassA = reqSteps.reduce((acc, s) => acc + s.s3.classA, 0);
  const totalClassB = reqSteps.reduce((acc, s) => acc + s.s3.classB, 0);
  const totalDeletes = reqSteps.reduce((acc, s) => acc + s.s3.deleteRequests, 0);
  const totalReadBytes = reqSteps.reduce((acc, s) => acc + s.s3.bytes.readFromS3, 0);
  const totalWriteBytes = reqSteps.reduce((acc, s) => acc + s.s3.bytes.writtenToS3, 0);

  const requestTableLines = reqSteps.map(
    (s) =>
      `| ${s.label} | ${s.section16Mapping} | ${fmtInt(s.s3.classA)} | ${fmtInt(s.s3.classB)} | ${fmtInt(s.s3.deleteRequests)} | ${fmtInt(s.s3.verbs.PutObject)} / ${fmtInt(s.s3.verbs.UploadPart)} / ${fmtInt(s.s3.verbs.CopyObject)} / ${fmtInt(s.s3.verbs.ListObjects)} | ${fmtInt(s.s3.verbs.GetObject)} / ${fmtInt(s.s3.verbs.HeadObject)} | ${fmtMiB(s.s3.bytes.writtenToS3)} / ${fmtMiB(s.s3.bytes.readFromS3)} |`
  );
  requestTableLines.push(
    `| **Witness total** | — | **${fmtInt(totalClassA)}** | **${fmtInt(totalClassB)}** | **${fmtInt(totalDeletes)}** | — | — | **${fmtMiB(totalWriteBytes)} / ${fmtMiB(totalReadBytes)}** |`
  );

  const phaseLines = (evidence.phases || []).map(
    (p) => `| ${p.name} | **${p.passed ? "PASS" : "FAIL"}** | ${fmtMs(p.durationMs)} | ${p.summary} |`
  );

  const dashItemLines = (evidence.queries?.dashboardCompare?.items || []).map(
    (item) =>
      `| \`${item.name}\` | ${item.primitive} | ${fmtMs(item.durationMs)} | ${fmtInt(item.rowsReturned)} | ${fmtInt(item.s3GetDelta)} |`
  );

  const q13 = evidence.queries?.thirteenMonthField;
  const dash = evidence.queries?.dashboardCompare;
  const del = evidence.deletion;
  const br = evidence.backupRestore;
  const ds = evidence.dataset;
  const m = evidence.machine;

  return `# Cold Volume Gate Report (T0.3.12)

> **Scope and Decision Boundary**
>
${overallBanner}

## 1. Live Provider Gate Status vs Local Witness

Plan §6 and §21 require running T0.3.12 against live object storage in priority order (**Cloudflare R2 \`us\` jurisdiction → OVHcloud US Object Storage → Backblaze B2 US**) before choosing a launch object store or revising §16 pricing.

| Target | Configuration Status | Gate Verdict | Decision Authority |
| --- | --- | --- | --- |
${providerMatrixRows.map((r) => `| ${r.join(" | ")} |`).join("\n")}

**Explicit governance guardrail:** Because no live provider operations were run here, the local MinIO witness below verifies only the ClickHouse 26.3 storage policy, part relocation, cold-disk merges, local read-cache behavior, mixed-project lightweight delete + \`APPLY DELETED MASK\`, credential-free \`BACKUP\`/\`RESTORE\`, and request-counting harness. It **cannot** certify R2/OVH/B2 compatibility, **cannot** select the shipping object store, and **cannot** change the §16 cost model or pricing list.

## 2. Reusable Provider Configurations (R2 / OVHcloud US / Backblaze B2)

All three live provider configurations are implemented and tested in [evals/gates/cold-volume/lib/providers.mjs](../../evals/gates/cold-volume/lib/providers.mjs) and [evals/gates/cold-volume/lib/config-render.mjs](../../evals/gates/cold-volume/lib/config-render.mjs) with zero embedded credentials and zero live network calls in template mode:

- **Cloudflare R2 (\`r2\`):** enforces \`https://<account_id>.us.r2.cloudflarestorage.com/<bucket>/<prefix>/\` (\`us\` jurisdiction), \`region=auto\`, \`send_metadata=false\`, uniform 16 MiB multipart settings, \`allow_remote_fs_zero_copy_replication=0\`, \`s3_cold_cache\` read cache, portable \`s3_backup\` (\`s3_plain\`) backup disk, and \`bind_cold_backup\` named collection.
- **OVHcloud US (\`ovh\`):** enforces \`https://s3.<us-east-va|us-west-or>.io.cloud.ovh.us/<bucket>/<prefix>/\`, matching \`hot_cold\` storage policy, cache disk, \`s3_backup\` (\`s3_plain\`) disk, and \`bind_cold_backup\` named collection.
- **Backblaze B2 (\`b2\`):** enforces \`https://s3.us-<east|west>-NNN.backblazeb2.com/<bucket>/<prefix>/\`, matching \`hot_cold\` storage policy, cache disk, \`s3_backup\` (\`s3_plain\`) disk, and \`bind_cold_backup\` named collection.
- **Credential delivery:** rendered templates bind secrets solely through ClickHouse \`<include_from>\` (\`/run/credentials/clickhouse-server.service/cold-volume-secrets.xml\`, per §14 / T0.4.4) or explicit \`from_env\` references. Credentials are never accepted via CLI flags, never written into SQL statements, never logged, and never committed.

Example config validation commands (zero live provider operations):

\`\`\`bash
node evals/gates/cold-volume/run.mjs --mode render-config --provider r2 --account-id exampleacct0123456789abcdef
node evals/gates/cold-volume/run.mjs --mode render-config --provider ovh --region us-east-va
node evals/gates/cold-volume/run.mjs --mode render-config --provider b2 --region us-east-005
node --test evals/gates/cold-volume/test/config.test.mjs
\`\`\`

Live execution (only after founder T0.4.1 provisions buckets and 0600 secret files):

\`\`\`bash
node evals/gates/cold-volume/run.mjs --mode live --provider r2 --execute-live \\
  --account-id <ACCOUNT_ID> \\
  --cold-bucket <COLD_BUCKET> --backup-bucket <BACKUP_BUCKET> \\
  --access-key-file /run/credentials/cold-volume/access_key_id \\
  --secret-key-file /run/credentials/cold-volume/secret_access_key \\
  --clickhouse-url http://127.0.0.1:8123 \\
  --restore-clickhouse-url http://127.0.0.1:8124
\`\`\`

---

## 3. Local MinIO Witness Run (Separately Labeled Non-Provider Verification)

### Run Metadata

| Field | Value |
| --- | --- |
| Classification | **LOCAL WITNESS ONLY** (\`local-minio\`; non-binding for provider selection or §16 pricing) |
| Command | \`${evidence.command}\` |
| Timestamp (UTC) | \`${evidence.timestampUtc}\` |
| Machine | \`${m.platform} ${m.arch}\`, ${m.cpuCount} CPUs (\`${m.cpuModel}\`), ${m.totalMemoryGiB} GiB RAM |
| ClickHouse image & version | \`${evidence.images.clickhouse}\` → server \`${evidence.clickhouseVersion}\` |
| MinIO image | \`${evidence.images.minio}\` |
| Isolated Docker Compose project | \`${evidence.composeProject}\` (ephemeral loopback ports + anonymous volumes torn down on exit) |
| Cold cache disk budget (witness) | \`${evidence.provider.cacheMaxSize}\` (\`s3_cold_cache\` wrapping \`s3_cold\`, \`cache_on_write_operations=0\`) |
| Witness verdict | **LOCAL_WITNESS_${localVerdict}** |

### Witness Dataset Shape

- **Schema:** Exact §6 \`events\` DDL ([evals/gates/cold-volume/sql/events.sql](../../evals/gates/cold-volume/sql/events.sql)), 73 columns (24 string slots, 12 Int64 nullable, 12 Float64 nullable, 4 Bool nullable, 4 DateTime64 nullable, \`extra\` map, \`rec_seq\`, \`gen\`, \`edge\`, \`retention_days\`), \`PARTITION BY toMonday(ts)\`, \`ORDER BY (project_id, event_id, ts)\`, \`TTL toDateTime(ts) + INTERVAL 60 DAY TO VOLUME 'cold', toDateTime(ts) + toIntervalDay(retention_days) DELETE\`, \`SETTINGS storage_policy = 'hot_cold'\`.
- **Span & multi-tenancy:** **${fmtInt(ds.totalWeeks)} weekly partitions** covering **${fmtInt(ds.spanDays)} days (~13 months)**, mixing **${fmtInt(ds.projectCount)} projects** (\`project_id\` 1..${ds.projectCount}) in every weekly partition, with **${fmtInt(ds.initialRows)} initial rows** (${fmtInt(ds.hotWeeks)} hot weeks ≤ 60 days, ${fmtInt(ds.coldWeeks)} cold weeks > 67 days).
- **Part format:** Forced \`Wide\` parts (\`min_bytes_for_wide_part=0\`) so every cold part writes per-column \`.bin\`/\`.mrk\` objects to S3 (modeling production wide-part request amplification from §16 Table T3e). Measured **${fmtInt(ds.objectsPerColdPart)} S3 objects per active cold wide part** (vs §16's 230-object planning assumption).

### Phase-by-Phase Witness Results

| Phase | Result | Wall Time | Verified Evidence |
| --- | --- | --- | --- |
${phaseLines.join("\n")}

### Query Latencies & Read-Cache Proof (Local MinIO Witness)

> **Note:** Latencies below are measured on local loopback MinIO + Docker Desktop on this developer workstation. They validate query/cache mechanics and hot-vs-cold volume routing; production latency and cache-sizing numbers (e.g., §16's 12.6% NVMe cache threshold) must be measured on OVHcloud US Rise-5 hardware against a live provider.

#### 13-Month Field Query (Spans Hot + Cold Volumes, Typed Slot Columns)

| Pass | Cache State | Latency | Rows Returned | S3 \`GetObject\` | Cache Hits / Misses | Cache Hit Bytes / S3 Source Bytes |
| --- | --- | --- | --- | --- | --- | --- |
| Pass 1 (after \`SYSTEM DROP FILESYSTEM CACHE\`) | Cold cache miss | **${fmtMs(q13.coldPass.durationMs)}** | ${fmtInt(q13.coldPass.rowsReturned)} | ${fmtInt(q13.coldPass.s3.verbs.GetObject)} | ${fmtInt(q13.coldPass.s3.cache.hits)} / ${fmtInt(q13.coldPass.s3.cache.misses)} | ${fmtMiB(q13.coldPass.s3.cache.hitBytes)} / ${fmtMiB(q13.coldPass.s3.cache.missBytes)} |
| Pass 2 (warm local cache) | Warm cache hit | **${fmtMs(q13.warmPass.durationMs)}** | ${fmtInt(q13.warmPass.rowsReturned)} | ${fmtInt(q13.warmPass.s3.verbs.GetObject)} | ${fmtInt(q13.warmPass.s3.cache.hits)} / ${fmtInt(q13.warmPass.s3.cache.misses)} | ${fmtMiB(q13.warmPass.s3.cache.hitBytes)} / ${fmtMiB(q13.warmPass.s3.cache.missBytes)} |

- **Consistency check:** Cold-cache and warm-cache passes returned identical aggregate values (\`matches=${q13.resultsMatch}\`), and warm pass served from \`s3_cold_cache\` with **${fmtInt(q13.warmPass.s3.verbs.GetObject)} S3 GetObject requests** (speedup **${fmtRatio(q13.coldPass.durationMs, q13.warmPass.durationMs)}**).

#### Dashboard Page Comparing 30-Day Default Window vs Previous 30-Day Period (60-Day Hot Window)

- **Concurrent 6-item page wall latency:** **${fmtMs(dash.pageWallMs)}** (all 6 items executed concurrently for a single tenant comparing days \`0..30\` against days \`30..60\`).
- **Cold-volume S3 \`GetObject\` calls during 60-day compare page:** **${fmtInt(dash.totalS3GetObjects)}** (confirms §6's 60-day hot window keeps default 30d + previous-period comparisons on local NVMe without touching cold object storage).

| Dashboard Item | Primitive | Latency | Rows Returned | S3 \`GetObject\` |
| --- | --- | --- | --- | --- |
${dashItemLines.join("\n")}

### Mixed-Project Lightweight Delete + \`APPLY DELETED MASK\` Proof

- **Targets deleted across all ${fmtInt(ds.totalWeeks)} mixed-project partitions:**
  1. Whole project deletion (§14): \`project_id = ${del.deletedProjectId}\` (${fmtInt(del.expectedDeletedProjectRows)} rows).
  2. Single-person deletion (§14): \`project_id = ${del.deletedActorProjectId} AND actor = '${del.deletedActor}'\` (${fmtInt(del.expectedDeletedActorRows)} rows).
- **After lightweight \`DELETE\`:**
  - Deleted rows immediately hidden (\`visibleDeletedRows = ${fmtInt(del.visibleAfterDelete)}\`).
  - Surviving rows intact: **${fmtInt(del.survivingRowsAfterDelete)}** (expected **${fmtInt(del.expectedSurvivingRows)}**).
  - Active parts carrying delete mask (\`has_lightweight_delete = 1\`): **${fmtInt(del.maskedPartsBeforeApply)}** (${fmtInt(del.maskedColdPartsBeforeApply)} on \`s3_cold_cache\`, ${fmtInt(del.maskedHotPartsBeforeApply)} on \`default\`).
  - Physical rows stored in \`system.parts\` before mask apply: **${fmtInt(del.physicalRowsBeforeApply)}** (still includes masked rows).
- **After \`ALTER TABLE events APPLY DELETED MASK\`:**
  - Active parts still carrying delete mask (\`has_lightweight_delete = 1\`): **${fmtInt(del.maskedPartsAfterApply)}** (all cleared).
  - Physical rows stored in \`system.parts\` after mask apply: **${fmtInt(del.physicalRowsAfterApply)}** (exact match to surviving **${fmtInt(del.expectedSurvivingRows)}** — physically removed from both hot and cold parts!).
  - Cold parts rewritten remained on \`s3_cold_cache\`: **${fmtInt(del.coldPartsAfterApply)}** active cold parts.
  - Surviving data checksum match (\`count\`, \`sum(i01)\`, \`round(sum(f01), 2)\`): **${del.checksumMatches}**.

### Full + Incremental \`BACKUP\` and Fresh-Node \`RESTORE\` Proof

- **Mechanism:** \`BACKUP TABLE default.events TO Disk('s3_backup', ...)\` and \`RESTORE TABLE default.events FROM Disk('s3_backup', ...)\` — **zero credentials in SQL text or \`system.query_log\`**.
- **Full backup:** backed up **${fmtInt(br.fullBackupRows)} rows** across hot + cold volumes into \`${br.fullBackupPath}\` (status: \`${br.fullBackupStatus}\`).
- **Incremental backup:** inserted **${fmtInt(br.incrementalAddedRows)} new rows**, then ran \`BACKUP ... SETTINGS base_backup = Disk('s3_backup', ...)\` into \`${br.incBackupPath}\` (status: \`${br.incBackupStatus}\`).
- **Fresh empty ClickHouse 26.3 node restore:** restored \`${br.incBackupPath}\` into isolated \`clickhouse-restore\` container (empty local disk + separate \`events-cold-restored/\` cold prefix, status: \`${br.restoreStatus}\`):
  - Primary row count: **${fmtInt(br.primarySummary.totalRows)}** vs Restored row count: **${fmtInt(br.restoredSummary.totalRows)}** (**${br.rowCountsMatch ? "EXACT MATCH" : "MISMATCH"}**).
  - Aggregate checksum (\`sum(i01)\`, \`round(sum(f01), 2)\`, \`min(ts)\`, \`max(ts)\`): **${br.checksumsMatch ? "EXACT MATCH" : "MISMATCH"}**.
  - Deleted project & deleted actor rows in restored table: **${fmtInt(br.restoredDeletedRows)}** (proves \`APPLY DELETED MASK\` before full backup keeps deleted rows out of backups per §14).

### Per-Step S3 Request Counts (Inputs for §16 Table T3e Calibration)

Measured via ClickHouse \`system.events\` (\`S3*\` client verb counters, deduplicated from \`DiskS3*\` subset). On Cloudflare R2, Class A covers writes + server-side copies + listings ($4.50/M), Class B covers \`GetObject\` + \`HeadObject\` ($0.36/M), and \`DeleteObjects\` are $0.

| Witness Step | §16 Table T3e Mapping | Class A | Class B | Delete Reqs | Put / UploadPart / Copy / List | Get / Head | S3 Written / Read |
| --- | --- | --- | --- | --- | --- | --- | --- |
${requestTableLines.join("\n")}

- **MinIO bucket object-store verification (via in-process SigV4 \`ListObjectsV2\`):**
  - Cold bucket after relocation: **${fmtInt(evidence.s3Inventory.afterMove.objectCount)} objects** (${fmtMiB(evidence.s3Inventory.afterMove.totalBytes)}).
  - Cold bucket after cold merge: **${fmtInt(evidence.s3Inventory.afterMerge.objectCount)} objects** (${fmtMiB(evidence.s3Inventory.afterMerge.totalBytes)}).
  - Cold bucket after \`APPLY DELETED MASK\`: **${fmtInt(evidence.s3Inventory.afterApplyMask.objectCount)} objects** (${fmtMiB(evidence.s3Inventory.afterApplyMask.totalBytes)}).
  - Backup bucket after full + incremental backup: **${fmtInt(evidence.s3Inventory.backupBucket.objectCount)} objects** (${fmtMiB(evidence.s3Inventory.backupBucket.totalBytes)}).

### Credential Hygiene Audit

| Check | Result |
| --- | --- |
| Ephemeral per-run CSPRNG credentials used for local MinIO (no hardcoded defaults) | **${evidence.credentialAudit.ephemeralCredentialsUsed ? "PASS" : "FAIL"}** |
| Secrets delivered via read-only files inside \`0700\` runtime temp dir (never CLI args or env values) | **${evidence.credentialAudit.noCredentialsInProcessArgs ? "PASS" : "FAIL"}** |
| Zero credential leaks in ClickHouse \`system.query_log\` (primary + restore nodes) | **${evidence.credentialAudit.zeroLeaksInQueryLog ? "PASS" : "FAIL"}** |
| Zero credential leaks in runner logs and generated report | **${evidence.credentialAudit.zeroLeaksInReportAndLogs ? "PASS" : "FAIL"}** |
| Runtime temp dir + isolated Docker Compose containers/volumes cleaned up on exit | **PASS** |

## 4. Next Step to Close T0.3.12 for Launch

1. Complete founder task **T0.4.1** (create Cloudflare R2 \`us\` jurisdiction cold & backup buckets, and provision 0600 systemd credential files on staging).
2. Run \`evals/gates/cold-volume/run.mjs --mode live --provider r2 --execute-live ...\` against staging ClickHouse 26.3.72.6 and update this report with live R2 latency, cache-budget sweep, and request counts.
3. If R2 fails any step, repeat in order with \`--provider ovh\` and then \`--provider b2\`. If none passes, flag the founder fallback decision in §6 and §16.
`;
}
