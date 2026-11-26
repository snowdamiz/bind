#!/usr/bin/env node
// Bind T0.3.12 Cold Volume Gate Runner (§6, §14, §15, §16, §21)
//
// Modes:
//   --mode local-witness (default)
//       Starts an isolated Docker Compose stack (ClickHouse 26.3.72.6 primary + restore
//       + local MinIO) with ephemeral CSPRNG credentials in 0700 temp secret files, runs
//       the full cold-volume witness (relocation, cold merge, cache miss vs warm hit,
//       13-month field query, 6-item 30d-vs-prev-30d dashboard page, mixed-project
//       lightweight DELETE + APPLY DELETED MASK, full+incremental BACKUP & fresh-node
//       RESTORE, S3 request counting, credential-leak audit), and tears everything down.
//       ZERO live provider operations. Separately labeled; CANNOT select a launch
//       provider or change §16 pricing.
//
//   --mode render-config --provider r2|ovh|b2|local-minio
//       Validates provider configuration and renders ClickHouse XML + events.sql with
//       ZERO embedded credentials and ZERO live network calls.
//
//   --mode live --provider r2|ovh|b2 --execute-live
//       Reusable live-provider gate harness (for post-T0.4.1 staging runs). Refuses to
//       execute without explicit `--execute-live` and 0600 credential files.

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

import { getProvider, resolveProviderConfig } from "./lib/providers.mjs";
import {
  readSecretFile,
  renderClickHouseConfigXml,
  renderEventsDdl,
  renderRuntimeSecretsIncludeXml,
} from "./lib/config-render.mjs";
import { S3SigV4Client } from "./lib/s3-sigv4.mjs";
import { ClickHouseClient, diffEvents, summarizeS3Delta } from "./lib/clickhouse.mjs";
import { renderColdVolumeReport } from "./lib/report.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "../../..");

const DEFAULT_CLICKHOUSE_IMAGE = "clickhouse/clickhouse-server:26.3.72.6";
const DEFAULT_MINIO_IMAGE =
  "cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0";

const USERS_XML = `<?xml version="1.0"?>
<clickhouse>
    <profiles>
        <default>
            <log_queries>1</log_queries>
            <enable_filesystem_cache>1</enable_filesystem_cache>
            <enable_filesystem_cache_on_write_operations>0</enable_filesystem_cache_on_write_operations>
        </default>
    </profiles>
    <users>
        <default>
            <named_collection_control>1</named_collection_control>
            <access_management>1</access_management>
        </default>
    </users>
</clickhouse>
`;

function renderLocalLimitsXml(maxMemoryBytes = 3221225472) {
  return `<?xml version="1.0"?>
<clickhouse>
    <max_server_memory_usage>${maxMemoryBytes}</max_server_memory_usage>
    <mark_cache_size>67108864</mark_cache_size>
    <uncompressed_cache_size>33554432</uncompressed_cache_size>
    <background_pool_size>6</background_pool_size>
    <background_merges_mutations_concurrency_ratio>2</background_merges_mutations_concurrency_ratio>
    <background_move_pool_size>8</background_move_pool_size>
    <max_concurrent_queries>32</max_concurrent_queries>
    <merge_tree>
        <number_of_free_entries_in_pool_to_execute_mutation>10</number_of_free_entries_in_pool_to_execute_mutation>
        <number_of_free_entries_in_pool_to_lower_max_size_of_merge>6</number_of_free_entries_in_pool_to_lower_max_size_of_merge>
        <number_of_free_entries_in_pool_to_execute_optimize_entire_partition>6</number_of_free_entries_in_pool_to_execute_optimize_entire_partition>
    </merge_tree>
    <logger>
        <level>warning</level>
        <console>1</console>
    </logger>
</clickhouse>
`;
}

function chunkArray(arr, size) {
  const out = [];
  for (let i = 0; i < arr.length; i += size) {
    out.push(arr.slice(i, i + size));
  }
  return out;
}

export function parseArgs(argv) {
  const args = {
    mode: "local-witness",
    provider: "local-minio",
    accountId: "",
    region: "",
    coldBucket: "",
    backupBucket: "",
    coldPrefix: "events-cold",
    backupPrefix: "events-backups",
    cacheMaxSize: "64Mi",
    credentialBinding: "systemd_include",
    engine: "MergeTree",
    rowsPerWeek: 4800,
    totalWeeks: 56,
    projectCount: 24,
    coldMultiPartWeeks: 10,
    writeReport: "",
    outDir: "",
    executeLive: false,
    accessKeyFile: "",
    secretKeyFile: "",
    backupAccessKeyFile: "",
    backupSecretKeyFile: "",
    clickhouseUrl: "",
    restoreClickhouseUrl: "",
    clickhouseImage: process.env.BIND_CLICKHOUSE_IMAGE || DEFAULT_CLICKHOUSE_IMAGE,
    minioImage: process.env.BIND_MINIO_IMAGE || DEFAULT_MINIO_IMAGE,
  };

  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`Missing value for ${flag}`);
      i += 1;
      return argv[i];
    };
    switch (flag) {
      case "--mode":
        args.mode = next();
        break;
      case "--provider":
        args.provider = next();
        break;
      case "--account-id":
        args.accountId = next();
        break;
      case "--region":
        args.region = next();
        break;
      case "--cold-bucket":
        args.coldBucket = next();
        break;
      case "--backup-bucket":
        args.backupBucket = next();
        break;
      case "--cold-prefix":
        args.coldPrefix = next();
        break;
      case "--backup-prefix":
        args.backupPrefix = next();
        break;
      case "--cache-max-size":
        args.cacheMaxSize = next();
        break;
      case "--credential-binding":
        args.credentialBinding = next();
        break;
      case "--engine":
        args.engine = next();
        break;
      case "--rows-per-week":
        args.rowsPerWeek = Number(next());
        break;
      case "--total-weeks":
        args.totalWeeks = Number(next());
        break;
      case "--project-count":
        args.projectCount = Number(next());
        break;
      case "--cold-multi-part-weeks":
        args.coldMultiPartWeeks = Number(next());
        break;
      case "--write-report":
        args.writeReport = next();
        break;
      case "--out-dir":
        args.outDir = next();
        break;
      case "--execute-live":
        args.executeLive = true;
        break;
      case "--access-key-file":
        args.accessKeyFile = next();
        break;
      case "--secret-key-file":
        args.secretKeyFile = next();
        break;
      case "--backup-access-key-file":
        args.backupAccessKeyFile = next();
        break;
      case "--backup-secret-key-file":
        args.backupSecretKeyFile = next();
        break;
      case "--clickhouse-url":
        args.clickhouseUrl = next();
        break;
      case "--restore-clickhouse-url":
        args.restoreClickhouseUrl = next();
        break;
      case "--access-key":
      case "--secret-key":
      case "--secret-access-key":
      case "--access-key-id":
        throw new Error(
          `Refusing '${flag}': credentials are NEVER accepted via process arguments. Use --access-key-file / --secret-key-file (0600 files).`
        );
      case "--help":
      case "-h":
        printUsage();
        process.exit(0);
        break;
      default:
        throw new Error(`Unknown flag '${flag}'`);
    }
  }
  return args;
}

function printUsage() {
  process.stdout.write(`Bind T0.3.12 Cold Volume Gate Runner

Usage:
  node evals/gates/cold-volume/run.mjs --mode local-witness [--write-report docs/gates/cold-volume.md]
  node evals/gates/cold-volume/run.mjs --mode render-config --provider r2|ovh|b2 [--account-id <id>] [--region <r>] [--out-dir <dir>]
  node evals/gates/cold-volume/run.mjs --mode live --provider r2|ovh|b2 --execute-live --access-key-file <0600> --secret-key-file <0600> --clickhouse-url <url> --restore-clickhouse-url <url>

Security rules:
  - Credentials are NEVER accepted on CLI args, embedded in source/templates, or logged.
  - --mode local-witness runs ONLY against isolated local MinIO + ClickHouse 26.3 and cannot select a launch provider or change §16 pricing.
`);
}

function assert263ClickHouseImage(image) {
  if (!/26\.3/.test(image)) {
    throw new Error(`ClickHouse image must pin the 26.3 LTS line; got '${image}'`);
  }
}

function getMachineInfo() {
  const cpus = os.cpus();
  return {
    platform: os.platform(),
    arch: os.arch(),
    cpuCount: cpus.length,
    cpuModel: cpus[0]?.model || "unknown",
    totalMemoryGiB: (os.totalmem() / (1024 ** 3)).toFixed(1),
  };
}

function createEphemeralCredentials() {
  // Never use static defaults like minioadmin; generate CSPRNG per-run secrets.
  return {
    accessKeyId: `bk${crypto.randomBytes(12).toString("hex")}`,
    secretAccessKey: crypto.randomBytes(24).toString("base64url"),
  };
}

function scrubSecrets(text, secrets) {
  let out = String(text || "");
  for (const s of secrets) {
    if (s) out = out.split(s).join("[REDACTED]");
  }
  return out;
}

function dockerCompose(project, args, env) {
  const composeFile = path.join(__dirname, "compose.local.yml");
  return execFileSync("docker", ["compose", "-p", project, "-f", composeFile, ...args], {
    env: { ...process.env, ...env },
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  }).trim();
}

function parsePublishedPort(portOutput) {
  const line = portOutput.split("\n").map((l) => l.trim()).find(Boolean);
  if (!line) throw new Error(`Empty docker compose port output`);
  const match = line.match(/:(\d+)$/);
  if (!match) throw new Error(`Could not parse published port from '${line}'`);
  return Number(match[1]);
}

async function waitForHttpOk(url, timeoutMs = 45_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(url);
      if (res.ok) return;
    } catch {
      // retry
    }
    await new Promise((r) => setTimeout(r, 300));
  }
  throw new Error(`Timed out waiting for HTTP 200 at ${url}`);
}

function formatUtcTimestamp(date) {
  return date.toISOString().replace("T", " ").replace("Z", "");
}

function mondayStartUtc(date) {
  const d = new Date(Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), date.getUTCDate()));
  const day = d.getUTCDay(); // 0=Sun..6=Sat
  const diffToMonday = day === 0 ? -6 : 1 - day;
  d.setUTCDate(d.getUTCDate() + diffToMonday);
  return d;
}

/**
 * Build a multi-partition INSERT that writes `rowsPerWeek` rows into each Monday-aligned
 * week in `weekStartMsList`, creating one Wide part per partition in a single query.
 */
function buildBatchWeeksInsertSql({
  tableName,
  weekStartMsList,
  rowsPerWeek,
  projectCount,
  recSeqOffset,
  partSeedOffset,
  intraWeekOffsetMs = 0,
}) {
  const totalRows = weekStartMsList.length * rowsPerWeek;
  const startTimestamps = weekStartMsList
    .map((ms) => `toDateTime64('${formatUtcTimestamp(new Date(ms + intraWeekOffsetMs))}', 3, 'UTC')`)
    .join(", ");

  // Spread rows across 4.5 days (388,800,000 ms) inside each Monday-aligned week so even
  // with intraWeekOffsetMs = 12h every row remains strictly inside its Monday partition.
  return `
INSERT INTO ${tableName}
SELECT
    toUInt32(1 + (row_in_week % ${projectCount})) AS project_id,
    toUInt64(101 + (intDiv(row_in_week, ${projectCount}) % 6)) AS event_id,
    toUInt64(1001 + (intDiv(row_in_week, ${projectCount}) % 12)) AS template_id,
    toUInt32(1) AS parser_version,
    week_base_ts + toIntervalMillisecond(toInt64((row_in_week * 388799000) / ${Math.max(rowsPerWeek, 1)})) AS ts,
    week_base_ts + toIntervalMillisecond(toInt64((row_in_week * 388799000) / ${Math.max(rowsPerWeek, 1)}) + 1500) AS ingest_ts,
    multiIf(row_in_week % 5 = 0, 'staging', 'production') AS env,
    multiIf(row_in_week % 3 = 0, 'billing', row_in_week % 3 = 1, 'api', 'auth') AS service,
    concat('v1.', toString((${partSeedOffset} + week_pos) % 20), '.', toString(row_in_week % 5)) AS release,
    toUInt8(multiIf(row_in_week % 17 = 0, 17, row_in_week % 31 = 0, 21, 9)) AS severity,
    concat('actor_', leftPad(toString(row_in_week % 50), 4, '0')) AS actor,
    concat('acct_', leftPad(toString(row_in_week % 15), 3, '0')) AS account,
    multiIf(row_in_week % 4 = 0, 'enterprise', row_in_week % 4 = 1, 'pro', row_in_week % 4 = 2, 'starter', 'free') AS s01,
    multiIf(row_in_week % 3 = 0, 'us-east', row_in_week % 3 = 1, 'us-west', 'us-central') AS s02,
    multiIf(row_in_week % 2 = 0, 'card', 'invoice') AS s03,
    multiIf(row_in_week % 11 = 0, 'failed', 'succeeded') AS s04,
    concat('ord_', toString(${recSeqOffset} + number)) AS s05,
    concat('req_', toString(${partSeedOffset} + week_pos), '_', toString(row_in_week % 1000)) AS s06,
    'USD' AS s07,
    concat('route_', toString(row_in_week % 8)) AS s08,
    '' AS s09, '' AS s10, '' AS s11, '' AS s12,
    '' AS s13, '' AS s14, '' AS s15, '' AS s16,
    '' AS s17, '' AS s18, '' AS s19, '' AS s20,
    '' AS s21, '' AS s22, '' AS s23, '' AS s24,
    toNullable(toInt64(100 + ((row_in_week + ${partSeedOffset} + week_pos) % 9900))) AS i01,
    toNullable(toInt64(5 + (row_in_week % 450))) AS i02,
    toNullable(toInt64(1 + (row_in_week % 10))) AS i03,
    toNullable(toInt64(multiIf(row_in_week % 17 = 0, 500, 200))) AS i04,
    CAST(NULL, 'Nullable(Int64)') AS i05, CAST(NULL, 'Nullable(Int64)') AS i06,
    CAST(NULL, 'Nullable(Int64)') AS i07, CAST(NULL, 'Nullable(Int64)') AS i08,
    CAST(NULL, 'Nullable(Int64)') AS i09, CAST(NULL, 'Nullable(Int64)') AS i10,
    CAST(NULL, 'Nullable(Int64)') AS i11, CAST(NULL, 'Nullable(Int64)') AS i12,
    toNullable(toFloat64(1.0 + ((row_in_week + ${partSeedOffset} + week_pos) % 9900) / 100.0)) AS f01,
    toNullable(toFloat64(0.005 + (row_in_week % 450) / 1000.0)) AS f02,
    CAST(NULL, 'Nullable(Float64)') AS f03, CAST(NULL, 'Nullable(Float64)') AS f04,
    CAST(NULL, 'Nullable(Float64)') AS f05, CAST(NULL, 'Nullable(Float64)') AS f06,
    CAST(NULL, 'Nullable(Float64)') AS f07, CAST(NULL, 'Nullable(Float64)') AS f08,
    CAST(NULL, 'Nullable(Float64)') AS f09, CAST(NULL, 'Nullable(Float64)') AS f10,
    CAST(NULL, 'Nullable(Float64)') AS f11, CAST(NULL, 'Nullable(Float64)') AS f12,
    toNullable(toBool(row_in_week % 9 = 0)) AS b01,
    toNullable(toBool(row_in_week % 4 != 3)) AS b02,
    CAST(NULL, 'Nullable(Bool)') AS b03, CAST(NULL, 'Nullable(Bool)') AS b04,
    toNullable(week_base_ts) AS t01,
    CAST(NULL, 'Nullable(DateTime64(3, \\'UTC\\'))') AS t02,
    CAST(NULL, 'Nullable(DateTime64(3, \\'UTC\\'))') AS t03,
    CAST(NULL, 'Nullable(DateTime64(3, \\'UTC\\'))') AS t04,
    map('tier', multiIf(row_in_week % 4 = 0, 'ent', 'std'), 'bucket', toString(row_in_week % 16)) AS extra,
    toUInt64(${recSeqOffset} + number) AS rec_seq,
    toUInt32(0) AS gen,
    toUInt8(0) AS edge,
    toUInt16(396) AS retention_days
FROM (
    SELECT
        number,
        intDiv(number, ${rowsPerWeek}) + 1 AS week_pos,
        number % ${rowsPerWeek} AS row_in_week,
        [${startTimestamps}][intDiv(number, ${rowsPerWeek}) + 1] AS week_base_ts
    FROM numbers(${totalRows})
)
`;
}

async function waitUntilCondition(
  fn,
  { timeoutMs = 180_000, intervalMs = 500, label = "condition", onProgress = null } = {}
) {
  const deadline = Date.now() + timeoutMs;
  let lastVal = null;
  let lastProgressLog = Date.now();
  while (Date.now() < deadline) {
    lastVal = await fn();
    if (lastVal.done) return lastVal;
    if (onProgress && Date.now() - lastProgressLog >= 5_000) {
      onProgress(lastVal);
      lastProgressLog = Date.now();
    }
    await new Promise((r) => setTimeout(r, intervalMs));
  }
  throw new Error(`Timed out waiting for ${label} after ${timeoutMs}ms (last=${JSON.stringify(lastVal)})`);
}

async function runCoreWitness({
  primaryCh,
  ensureRestoreClient,
  s3Client,
  providerConfig,
  args,
  executionKind,
  logSink,
  secretsToAudit,
  commandString,
  composeProject,
}) {
  const log = (msg) => {
    logSink.push(msg);
    process.stdout.write(`${msg}\n`);
  };

  const phases = [];
  const requestSteps = [];

  const clickhouseVersion = await primaryCh.waitReady(90_000);
  if (!clickhouseVersion.startsWith("26.3.")) {
    throw new Error(`Expected ClickHouse 26.3.x; primary reported '${clickhouseVersion}'`);
  }
  log(`[init] ClickHouse primary=${clickhouseVersion}`);

  // Verify storage policy hot_cold exists with hot=default, cold=s3_cold_cache
  const { rows: policyRows } = await primaryCh.queryJsonRows(
    "SELECT policy_name, volume_name, disks FROM system.storage_policies WHERE policy_name = 'hot_cold' ORDER BY volume_priority"
  );
  if (policyRows.length !== 2) {
    throw new Error(`Expected 2 volumes in hot_cold policy; got ${JSON.stringify(policyRows)}`);
  }
  log(`[init] Verified storage policy hot_cold: ${JSON.stringify(policyRows)}`);

  // Create events table from §6 DDL
  const ddlTemplate = fs.readFileSync(path.join(__dirname, "sql/events.sql"), "utf8");
  const ddl = renderEventsDdl(ddlTemplate, {
    tableName: "default.events",
    engine: args.engine,
    extraSettings: "min_bytes_for_wide_part = 0, min_rows_for_wide_part = 0, merge_with_ttl_timeout = 5",
  });
  await primaryCh.queryText("DROP TABLE IF EXISTS default.events SYNC");
  await primaryCh.queryText(ddl);

  // Build Monday-aligned 56-week schedule (~392 days, inside 396-day retention).
  // Weeks 1..8 stay strictly inside the 60-day hot window; week 9 straddles 60..67d;
  // Weeks 11..56 are strictly > 67 days old so every row in each weekly partition passes the 60-day move TTL.
  const currentMonday = mondayStartUtc(new Date());
  const weekEntries = [];
  for (let w = 1; w <= args.totalWeeks; w += 1) {
    const startMs = currentMonday.getTime() - w * 7 * 24 * 60 * 60 * 1000;
    const ageNewestRowDays = (Date.now() - (startMs + 5 * 24 * 60 * 60 * 1000)) / (24 * 60 * 60 * 1000);
    const ageOldestRowDays = (Date.now() - startMs) / (24 * 60 * 60 * 1000);
    const expectedVolume = ageNewestRowDays > 60.5 ? "cold" : ageOldestRowDays < 59.5 ? "hot" : "boundary";
    weekEntries.push({
      weekIndex: w,
      startMs,
      partitionId: new Date(startMs).toISOString().slice(0, 10),
      expectedVolume,
    });
  }
  const coldExpectedWeeks = weekEntries.filter((w) => w.expectedVolume === "cold");
  const hotExpectedWeeks = weekEntries.filter((w) => w.expectedVolume === "hot");
  const multiPartColdWeeks = coldExpectedWeeks
    .filter((_, idx) => idx % Math.max(1, Math.floor(coldExpectedWeeks.length / args.coldMultiPartWeeks)) === 0)
    .slice(0, args.coldMultiPartWeeks);
  const multiPartColdPartitions = new Set(multiPartColdWeeks.map((w) => w.partitionId));

  // ---------------------------------------------------------------------------
  // Phase 1: Populate mixed-project 13-month dataset on hot NVMe (moves & merges paused)
  // ---------------------------------------------------------------------------
  let t0 = performance.now();
  await primaryCh.queryText("SYSTEM STOP MOVES default.events");
  await primaryCh.queryText("SYSTEM STOP MERGES default.events");

  const halfRows = Math.floor(args.rowsPerWeek / 2);
  const singlePartWeeks = weekEntries.filter((w) => !multiPartColdPartitions.has(w.partitionId));

  // Keep insert chunks small (4 weekly Wide partitions per query) so simultaneous
  // 73-column Wide-part write buffers stay well under 500 MiB RAM.
  let recSeq = 1_000_000;
  let batchSeed = 10;
  for (const chunk of chunkArray(singlePartWeeks, 4)) {
    await primaryCh.queryText(
      buildBatchWeeksInsertSql({
        tableName: "default.events",
        weekStartMsList: chunk.map((w) => w.startMs),
        rowsPerWeek: args.rowsPerWeek,
        projectCount: args.projectCount,
        recSeqOffset: recSeq,
        partSeedOffset: batchSeed,
      }),
      { max_partitions_per_insert_block: 100 }
    );
    recSeq += chunk.length * args.rowsPerWeek;
    batchSeed += chunk.length;
  }

  for (const chunk of chunkArray(multiPartColdWeeks, 4)) {
    await primaryCh.queryText(
      buildBatchWeeksInsertSql({
        tableName: "default.events",
        weekStartMsList: chunk.map((w) => w.startMs),
        rowsPerWeek: halfRows,
        projectCount: args.projectCount,
        recSeqOffset: recSeq,
        partSeedOffset: 100 + batchSeed,
      }),
      { max_partitions_per_insert_block: 100 }
    );
    recSeq += chunk.length * halfRows;

    await primaryCh.queryText(
      buildBatchWeeksInsertSql({
        tableName: "default.events",
        weekStartMsList: chunk.map((w) => w.startMs),
        rowsPerWeek: args.rowsPerWeek - halfRows,
        projectCount: args.projectCount,
        recSeqOffset: recSeq,
        partSeedOffset: 200 + batchSeed,
        intraWeekOffsetMs: 12 * 3600 * 1000,
      }),
      { max_partitions_per_insert_block: 100 }
    );
    recSeq += chunk.length * (args.rowsPerWeek - halfRows);
    batchSeed += chunk.length;
  }

  const initialRows = weekEntries.length * args.rowsPerWeek;

  const { rows: preMoveParts } = await primaryCh.queryJsonRows(
    "SELECT disk_name, part_type, count() AS parts, sum(rows) AS rows FROM system.parts WHERE database='default' AND table='events' AND active=1 GROUP BY disk_name, part_type ORDER BY disk_name"
  );
  const preMoveHotParts = preMoveParts
    .filter((r) => r.disk_name === "default")
    .reduce((a, r) => a + Number(r.parts), 0);
  const preMoveWideParts = preMoveParts
    .filter((r) => r.part_type === "Wide")
    .reduce((a, r) => a + Number(r.parts), 0);
  if (preMoveHotParts === 0 || preMoveWideParts !== preMoveHotParts) {
    throw new Error(`Expected all initial parts to be Wide on default disk; got ${JSON.stringify(preMoveParts)}`);
  }
  const phase1Ms = performance.now() - t0;
  phases.push({
    name: "1. Multi-project 13-month populate (hot NVMe)",
    passed: true,
    durationMs: phase1Ms,
    summary: `${initialRows.toLocaleString("en-US")} rows across ${weekEntries.length} weekly partitions (${args.projectCount} projects/week), ${preMoveHotParts} Wide parts initially on \`default\``,
  });
  log(`[phase 1] Populated ${initialRows} rows in ${preMoveHotParts} Wide parts on hot NVMe (${phase1Ms.toFixed(0)} ms)`);

  // ---------------------------------------------------------------------------
  // Phase 2: Cold disk relocation (60-day TTL move to s3_cold_cache, merges still stopped)
  // ---------------------------------------------------------------------------
  t0 = performance.now();
  const evBeforeMove = await primaryCh.snapshotEvents();
  await primaryCh.queryText("SYSTEM START MOVES default.events");

  const expectedMinColdParts =
    coldExpectedWeeks.length + multiPartColdPartitions.size;

  const moveState = await waitUntilCondition(
    async () => {
      const { rows } = await primaryCh.queryJsonRows(
        "SELECT disk_name, count() AS parts, uniqExact(partition) AS partitions, sum(rows) AS rows FROM system.parts WHERE database='default' AND table='events' AND active=1 GROUP BY disk_name"
      );
      const cold = rows.find((r) => r.disk_name === "s3_cold_cache");
      const hot = rows.find((r) => r.disk_name === "default");
      const coldParts = Number(cold?.parts || 0);
      const hotParts = Number(hot?.parts || 0);
      return {
        done: coldParts >= expectedMinColdParts,
        coldParts,
        coldPartitions: Number(cold?.partitions || 0),
        hotParts,
        hotPartitions: Number(hot?.partitions || 0),
      };
    },
    {
      timeoutMs: 240_000,
      intervalMs: 500,
      label: "60-day TTL cold relocation",
      onProgress: (st) =>
        log(`[phase 2] moving parts to s3_cold_cache: ${st.coldParts}/${expectedMinColdParts} cold, ${st.hotParts} hot`),
    }
  );

  // Verify hot partitions (strictly < 60d) stayed on `default` NVMe and cold partitions (> 67d) moved to `s3_cold_cache`
  const { rows: hotCheck } = await primaryCh.queryJsonRows(`
    SELECT count() AS misplaced_hot
    FROM system.parts
    WHERE database='default' AND table='events' AND active=1
      AND partition IN (${hotExpectedWeeks.map((w) => `'${w.partitionId}'`).join(",")})
      AND disk_name != 'default'
  `);
  const { rows: coldCheck } = await primaryCh.queryJsonRows(`
    SELECT count() AS misplaced_cold
    FROM system.parts
    WHERE database='default' AND table='events' AND active=1
      AND partition IN (${coldExpectedWeeks.map((w) => `'${w.partitionId}'`).join(",")})
      AND disk_name != 's3_cold_cache'
  `);
  if (Number(hotCheck[0].misplaced_hot) !== 0 || Number(coldCheck[0].misplaced_cold) !== 0) {
    throw new Error(
      `TTL relocation mismatch: misplaced_hot=${hotCheck[0].misplaced_hot}, misplaced_cold=${coldCheck[0].misplaced_cold}`
    );
  }

  const evAfterMove = await primaryCh.snapshotEvents();
  const s3Move = summarizeS3Delta(diffEvents(evBeforeMove, evAfterMove));
  const invAfterMove = s3Client
    ? await s3Client.listPrefixStats(providerConfig.coldBucket, providerConfig.coldPrefix)
    : { objectCount: 0, totalBytes: 0 };
  const objectsPerColdPart =
    moveState.coldParts > 0 ? Math.round(invAfterMove.objectCount / moveState.coldParts) : 0;
  const phase2Ms = performance.now() - t0;

  requestSteps.push({
    label: `Move ${moveState.coldParts} cold parts (60d TTL)`,
    section16Mapping: "Move to the cold volume",
    s3: s3Move,
  });
  phases.push({
    name: "2. Cold disk relocation (60d TTL)",
    passed: true,
    durationMs: phase2Ms,
    summary: `${moveState.coldParts} parts (${moveState.coldPartitions} weeks) moved to \`s3_cold_cache\`; ${moveState.hotParts} parts (${moveState.hotPartitions} weeks) stayed on \`default\`; ${invAfterMove.objectCount.toLocaleString("en-US")} S3 objects`,
  });
  log(
    `[phase 2] Relocated ${moveState.coldParts} parts to s3_cold_cache (${invAfterMove.objectCount} objects, ~${objectsPerColdPart}/part, ClassA=${s3Move.classA}, ClassB=${s3Move.classB}, ${phase2Ms.toFixed(0)} ms)`
  );

  // ---------------------------------------------------------------------------
  // Phase 3: Merge parts in-place on cold disk
  // ---------------------------------------------------------------------------
  t0 = performance.now();
  const evBeforeMerge = await primaryCh.snapshotEvents();
  await primaryCh.queryText("SYSTEM START MERGES default.events");

  for (const partId of multiPartColdPartitions) {
    await primaryCh.queryText(`OPTIMIZE TABLE default.events PARTITION '${partId}' FINAL`);
  }

  const { rows: postMergeParts } = await primaryCh.queryJsonRows(
    "SELECT disk_name, count() AS parts, uniqExact(partition) AS partitions, sum(rows) AS rows FROM system.parts WHERE database='default' AND table='events' AND active=1 GROUP BY disk_name"
  );
  const coldAfterMerge = postMergeParts.find((r) => r.disk_name === "s3_cold_cache");
  const coldPartsAfterMerge = Number(coldAfterMerge?.parts || 0);
  if (coldPartsAfterMerge >= moveState.coldParts) {
    throw new Error(
      `Expected cold merge to reduce active cold parts (before=${moveState.coldParts}, after=${coldPartsAfterMerge})`
    );
  }
  const { rows: rowCountAfterMerge } = await primaryCh.queryJsonRows("SELECT count() AS c FROM default.events");
  if (Number(rowCountAfterMerge[0].c) !== initialRows) {
    throw new Error(`Row count mismatch after cold merge: got ${rowCountAfterMerge[0].c}, expected ${initialRows}`);
  }

  const evAfterMerge = await primaryCh.snapshotEvents();
  const s3Merge = summarizeS3Delta(diffEvents(evBeforeMerge, evAfterMerge));
  const invAfterMerge = s3Client
    ? await s3Client.listPrefixStats(providerConfig.coldBucket, providerConfig.coldPrefix)
    : { objectCount: 0, totalBytes: 0 };
  const phase3Ms = performance.now() - t0;

  requestSteps.push({
    label: `Merge ${multiPartColdPartitions.size} cold partitions in-place`,
    section16Mapping: "Merge or TTL rewrite on the cold volume",
    s3: s3Merge,
  });
  phases.push({
    name: "3. Cold disk in-place merges",
    passed: true,
    durationMs: phase3Ms,
    summary: `Merged ${multiPartColdPartitions.size} cold weekly partitions on \`s3_cold_cache\` (${moveState.coldParts} → ${coldPartsAfterMerge} active cold parts, rows preserved)`,
  });
  log(
    `[phase 3] Merged ${multiPartColdPartitions.size} cold partitions on cold disk (${moveState.coldParts} -> ${coldPartsAfterMerge} parts, ClassA=${s3Merge.classA}, ClassB=${s3Merge.classB}, ${phase3Ms.toFixed(0)} ms)`
  );

  // ---------------------------------------------------------------------------
  // Phase 4: Read through local cache (cold miss vs warm hit) & latency benchmarks
  // ---------------------------------------------------------------------------
  t0 = performance.now();
  // Drop filesystem cache so Pass 1 is a genuine cold-cache miss from object storage
  await primaryCh.queryText("SYSTEM DROP FILESYSTEM CACHE");

  const thirteenMonthFieldSql = `
SELECT
    toStartOfMonth(ts) AS month,
    s01 AS plan_tier,
    count() AS events_cnt,
    sum(i01) AS total_cents,
    round(avg(f01), 4) AS avg_amount_usd,
    quantileExact(0.95)(i02) AS p95_latency_ms
FROM default.events
WHERE project_id = 5
  AND event_id = 101
  AND ts >= now() - INTERVAL 396 DAY
  AND s04 = 'succeeded'
GROUP BY month, plan_tier
ORDER BY month, plan_tier
`;

  const evBefore13mCold = await primaryCh.snapshotEvents();
  const q13ColdRes = await primaryCh.queryJsonRows(thirteenMonthFieldSql);
  const evAfter13mCold = await primaryCh.snapshotEvents();
  const s313mCold = summarizeS3Delta(diffEvents(evBefore13mCold, evAfter13mCold));

  const evBefore13mWarm = await primaryCh.snapshotEvents();
  const q13WarmRes = await primaryCh.queryJsonRows(thirteenMonthFieldSql);
  const evAfter13mWarm = await primaryCh.snapshotEvents();
  const s313mWarm = summarizeS3Delta(diffEvents(evBefore13mWarm, evAfter13mWarm));

  const resultsMatch = JSON.stringify(q13ColdRes.rows) === JSON.stringify(q13WarmRes.rows);
  if (!resultsMatch || q13ColdRes.rows.length === 0) {
    throw new Error(`13-month field query cold/warm mismatch or empty result (rows=${q13ColdRes.rows.length})`);
  }
  if (s313mCold.verbs.GetObject === 0 || s313mCold.cache.misses === 0) {
    throw new Error(
      `Expected cold-cache pass to incur S3 GetObject and cache misses; got GetObject=${s313mCold.verbs.GetObject}, misses=${s313mCold.cache.misses}`
    );
  }
  if (s313mWarm.cache.hits === 0 || s313mWarm.verbs.GetObject >= s313mCold.verbs.GetObject) {
    throw new Error(
      `Expected warm-cache pass to serve from s3_cold_cache; got hits=${s313mWarm.cache.hits}, warmGet=${s313mWarm.verbs.GetObject}, coldGet=${s313mCold.verbs.GetObject}`
    );
  }

  requestSteps.push({
    label: "13-month field query (cold cache miss)",
    section16Mapping: "Queries that miss the read cache",
    s3: s313mCold,
  });
  requestSteps.push({
    label: "13-month field query (warm cache hit)",
    section16Mapping: "Cached cold read (0 S3 misses)",
    s3: s313mWarm,
  });

  // Dashboard page comparing default 30d window with previous 30d period (days 0..30 vs 30..60, all inside 60d hot window)
  const dashboardItemsSpec = [
    {
      name: "revenue_kpi_compare",
      primitive: "metric_tile (scalar compare)",
      sql: `
SELECT
    sumIf(f01, ts >= now() - INTERVAL 30 DAY) AS current_revenue,
    sumIf(f01, ts >= now() - INTERVAL 60 DAY AND ts < now() - INTERVAL 30 DAY) AS prev_revenue,
    countIf(ts >= now() - INTERVAL 30 DAY) AS current_orders,
    countIf(ts >= now() - INTERVAL 60 DAY AND ts < now() - INTERVAL 30 DAY) AS prev_orders
FROM default.events
WHERE project_id = 5 AND event_id = 101 AND ts >= now() - INTERVAL 60 DAY`,
    },
    {
      name: "daily_orders_series_compare",
      primitive: "timeseries (series compare)",
      sql: `
SELECT
    multiIf(ts >= now() - INTERVAL 30 DAY, 'current', 'previous') AS period,
    toDate(ts) AS day,
    count() AS orders,
    sum(f01) AS revenue
FROM default.events
WHERE project_id = 5 AND event_id = 101 AND ts >= now() - INTERVAL 60 DAY
GROUP BY period, day
ORDER BY period, day`,
    },
    {
      name: "plan_breakdown_compare",
      primitive: "bar (breakdown compare)",
      sql: `
SELECT
    s01 AS plan_tier,
    countIf(ts >= now() - INTERVAL 30 DAY) AS current_cnt,
    countIf(ts >= now() - INTERVAL 60 DAY AND ts < now() - INTERVAL 30 DAY) AS prev_cnt
FROM default.events
WHERE project_id = 5 AND event_id = 101 AND ts >= now() - INTERVAL 60 DAY
GROUP BY plan_tier
ORDER BY current_cnt DESC
LIMIT 10`,
    },
    {
      name: "latency_distribution_compare",
      primitive: "distribution (quantiles compare)",
      sql: `
SELECT
    multiIf(ts >= now() - INTERVAL 30 DAY, 'current', 'previous') AS period,
    quantileExact(0.50)(i02) AS p50_ms,
    quantileExact(0.95)(i02) AS p95_ms,
    quantileExact(0.99)(i02) AS p99_ms
FROM default.events
WHERE project_id = 5 AND ts >= now() - INTERVAL 60 DAY
GROUP BY period`,
    },
    {
      name: "top_actors_compare",
      primitive: "entity_list (entities compare)",
      sql: `
SELECT
    actor,
    countIf(ts >= now() - INTERVAL 30 DAY) AS current_events,
    countIf(ts >= now() - INTERVAL 60 DAY AND ts < now() - INTERVAL 30 DAY) AS prev_events
FROM default.events
WHERE project_id = 5 AND ts >= now() - INTERVAL 60 DAY
GROUP BY actor
ORDER BY current_events DESC
LIMIT 20`,
    },
    {
      name: "error_rate_compare",
      primitive: "metric_tile (error rate compare)",
      sql: `
SELECT
    countIf(severity >= 17 AND ts >= now() - INTERVAL 30 DAY) / greatest(countIf(ts >= now() - INTERVAL 30 DAY), 1) AS current_err_rate,
    countIf(severity >= 17 AND ts >= now() - INTERVAL 60 DAY AND ts < now() - INTERVAL 30 DAY) / greatest(countIf(ts >= now() - INTERVAL 60 DAY AND ts < now() - INTERVAL 30 DAY), 1) AS prev_err_rate
FROM default.events
WHERE project_id = 5 AND ts >= now() - INTERVAL 60 DAY`,
    },
  ];

  // Drop cache again before measuring the 60d compare page so any accidental cold S3 touch shows up immediately!
  await primaryCh.queryText("SYSTEM DROP FILESYSTEM CACHE");
  const evBeforeDash = await primaryCh.snapshotEvents();
  const dashStart = performance.now();
  const dashResults = await Promise.all(
    dashboardItemsSpec.map(async (item) => {
      const res = await primaryCh.queryJsonRows(item.sql);
      return {
        name: item.name,
        primitive: item.primitive,
        durationMs: res.durationMs,
        rowsReturned: res.rows.length,
      };
    })
  );
  const pageWallMs = performance.now() - dashStart;
  const evAfterDash = await primaryCh.snapshotEvents();
  const s3Dash = summarizeS3Delta(diffEvents(evBeforeDash, evAfterDash));
  const dashItems = dashResults.map((r) => ({ ...r, s3GetDelta: 0 }));
  if (s3Dash.verbs.GetObject !== 0) {
    throw new Error(
      `Expected 60-day previous-period comparison page to stay on hot NVMe (0 S3 GetObject), got ${s3Dash.verbs.GetObject}`
    );
  }
  const phase4Ms = performance.now() - t0;

  phases.push({
    name: "4. Cache read + 13m field & 60d dashboard compare",
    passed: true,
    durationMs: phase4Ms,
    summary: `13m field query ${q13ColdRes.durationMs.toFixed(1)} ms cold (${s313mCold.verbs.GetObject} S3 GETs) → ${q13WarmRes.durationMs.toFixed(1)} ms warm (${s313mWarm.verbs.GetObject} S3 GETs, ${s313mWarm.cache.hits} cache hits); 6-item 60d compare page ${pageWallMs.toFixed(1)} ms (0 S3 GETs)`,
  });
  log(
    `[phase 4] 13m field query: cold=${q13ColdRes.durationMs.toFixed(1)}ms (GET=${s313mCold.verbs.GetObject}, misses=${s313mCold.cache.misses}) -> warm=${q13WarmRes.durationMs.toFixed(1)}ms (GET=${s313mWarm.verbs.GetObject}, hits=${s313mWarm.cache.hits}); 60d compare page=${pageWallMs.toFixed(1)}ms (S3 GET=${s3Dash.verbs.GetObject})`
  );

  // ---------------------------------------------------------------------------
  // Phase 5: Lightweight DELETE + ALTER TABLE ... APPLY DELETED MASK on mixed projects
  // ---------------------------------------------------------------------------
  t0 = performance.now();
  const deletedProjectId = 7;
  const deletedActorProjectId = 3;
  const deletedActor = "actor_0002";

  const { rows: preDelStats } = await primaryCh.queryJsonRows(`
    SELECT
      countIf(project_id = ${deletedProjectId}) AS del_proj_rows,
      countIf(project_id = ${deletedActorProjectId} AND actor = '${deletedActor}') AS del_actor_rows,
      countIf(NOT (project_id = ${deletedProjectId} OR (project_id = ${deletedActorProjectId} AND actor = '${deletedActor}'))) AS expected_surviving,
      sumIf(i01, NOT (project_id = ${deletedProjectId} OR (project_id = ${deletedActorProjectId} AND actor = '${deletedActor}'))) AS expected_sum_i01,
      round(sumIf(f01, NOT (project_id = ${deletedProjectId} OR (project_id = ${deletedActorProjectId} AND actor = '${deletedActor}'))), 2) AS expected_sum_f01
    FROM default.events
  `);
  const expectedDeletedProjectRows = Number(preDelStats[0].del_proj_rows);
  const expectedDeletedActorRows = Number(preDelStats[0].del_actor_rows);
  const expectedSurvivingRows = Number(preDelStats[0].expected_surviving);
  if (expectedDeletedProjectRows === 0 || expectedDeletedActorRows === 0) {
    throw new Error(
      `Expected non-zero rows for both delete targets; got projectRows=${expectedDeletedProjectRows}, actorRows=${expectedDeletedActorRows}`
    );
  }
  const expectedSumI01 = String(preDelStats[0].expected_sum_i01);
  const expectedSumF01 = Number(preDelStats[0].expected_sum_f01);

  const evBeforeDel = await primaryCh.snapshotEvents();
  await primaryCh.queryText(
    `DELETE FROM default.events WHERE project_id = ${deletedProjectId}`,
    { mutations_sync: 1 }
  );
  await primaryCh.queryText(
    `DELETE FROM default.events WHERE project_id = ${deletedActorProjectId} AND actor = '${deletedActor}'`,
    { mutations_sync: 1 }
  );
  const evAfterDel = await primaryCh.snapshotEvents();
  const s3LightweightDel = summarizeS3Delta(diffEvents(evBeforeDel, evAfterDel));

  const { rows: afterDelVis } = await primaryCh.queryJsonRows(`
    SELECT
      count() AS surviving,
      countIf(project_id = ${deletedProjectId} OR (project_id = ${deletedActorProjectId} AND actor = '${deletedActor}')) AS visible_deleted
    FROM default.events
  `);
  const visibleAfterDelete = Number(afterDelVis[0].visible_deleted);
  const survivingRowsAfterDelete = Number(afterDelVis[0].surviving);
  if (visibleAfterDelete !== 0 || survivingRowsAfterDelete !== expectedSurvivingRows) {
    throw new Error(
      `Post-delete visibility mismatch: visibleDeleted=${visibleAfterDelete}, surviving=${survivingRowsAfterDelete} (expected ${expectedSurvivingRows})`
    );
  }

  const { rows: maskedBeforeRows } = await primaryCh.queryJsonRows(`
    SELECT
      countIf(has_lightweight_delete = 1) AS masked_total,
      countIf(has_lightweight_delete = 1 AND disk_name = 's3_cold_cache') AS masked_cold,
      countIf(has_lightweight_delete = 1 AND disk_name = 'default') AS masked_hot,
      sum(rows) AS physical_rows
    FROM system.parts
    WHERE database='default' AND table='events' AND active=1
  `);
  const maskedPartsBeforeApply = Number(maskedBeforeRows[0].masked_total);
  const maskedColdPartsBeforeApply = Number(maskedBeforeRows[0].masked_cold);
  const maskedHotPartsBeforeApply = Number(maskedBeforeRows[0].masked_hot);
  const physicalRowsBeforeApply = Number(maskedBeforeRows[0].physical_rows);
  if (maskedColdPartsBeforeApply === 0 || physicalRowsBeforeApply !== initialRows) {
    throw new Error(
      `Expected lightweight delete masks on cold parts before APPLY DELETED MASK; got maskedCold=${maskedColdPartsBeforeApply}, physicalRows=${physicalRowsBeforeApply}`
    );
  }

  requestSteps.push({
    label: "Lightweight DELETE (1 project + 1 actor)",
    section16Mapping: "Immediate row hiding (pre-mask)",
    s3: s3LightweightDel,
  });

  // Now physically rewrite masked rows out of disk across hot + cold parts
  const evBeforeApply = await primaryCh.snapshotEvents();
  await primaryCh.queryText("ALTER TABLE default.events APPLY DELETED MASK", { mutations_sync: 1 });
  const evAfterApply = await primaryCh.snapshotEvents();
  const s3ApplyMask = summarizeS3Delta(diffEvents(evBeforeApply, evAfterApply));

  const { rows: maskedAfterRows } = await primaryCh.queryJsonRows(`
    SELECT
      countIf(has_lightweight_delete = 1) AS masked_total,
      countIf(disk_name = 's3_cold_cache') AS cold_parts,
      sum(rows) AS physical_rows
    FROM system.parts
    WHERE database='default' AND table='events' AND active=1
  `);
  const maskedPartsAfterApply = Number(maskedAfterRows[0].masked_total);
  const coldPartsAfterApply = Number(maskedAfterRows[0].cold_parts);
  const physicalRowsAfterApply = Number(maskedAfterRows[0].physical_rows);

  const { rows: postApplyChecksum } = await primaryCh.queryJsonRows(`
    SELECT count() AS c, sum(i01) AS sum_i01, round(sum(f01), 2) AS sum_f01
    FROM default.events
  `);
  const checksumMatches =
    Number(postApplyChecksum[0].c) === expectedSurvivingRows &&
    String(postApplyChecksum[0].sum_i01) === expectedSumI01 &&
    Number(postApplyChecksum[0].sum_f01) === expectedSumF01;

  if (maskedPartsAfterApply !== 0 || physicalRowsAfterApply !== expectedSurvivingRows || !checksumMatches) {
    throw new Error(
      `APPLY DELETED MASK verification failed: maskedAfter=${maskedPartsAfterApply}, physicalAfter=${physicalRowsAfterApply} (expected ${expectedSurvivingRows}), checksumMatches=${checksumMatches}`
    );
  }

  const invAfterApplyMask = s3Client
    ? await s3Client.listPrefixStats(providerConfig.coldBucket, providerConfig.coldPrefix)
    : { objectCount: 0, totalBytes: 0 };
  const phase5Ms = performance.now() - t0;

  requestSteps.push({
    label: `APPLY DELETED MASK (${maskedPartsBeforeApply} parts)`,
    section16Mapping: "Monthly delete pass on the cold volume",
    s3: s3ApplyMask,
  });
  phases.push({
    name: "5. Mixed-project DELETE + APPLY DELETED MASK",
    passed: true,
    durationMs: phase5Ms,
    summary: `Masked ${maskedPartsBeforeApply} parts (${maskedColdPartsBeforeApply} cold), then physically removed ${(initialRows - expectedSurvivingRows).toLocaleString("en-US")} rows (physical \`system.parts.rows\` ${physicalRowsBeforeApply.toLocaleString("en-US")} → ${physicalRowsAfterApply.toLocaleString("en-US")}, 0 masks remaining)`,
  });
  log(
    `[phase 5] DELETE + APPLY DELETED MASK complete: masked=${maskedPartsBeforeApply}->0, physicalRows=${physicalRowsBeforeApply}->${physicalRowsAfterApply}, ClassA=${s3ApplyMask.classA}, ClassB=${s3ApplyMask.classB} (${phase5Ms.toFixed(0)} ms)`
  );

  // ---------------------------------------------------------------------------
  // Phase 6: Full + Incremental BACKUP TO S3(named_collection) & Fresh-Node RESTORE
  // ---------------------------------------------------------------------------
  t0 = performance.now();
  const backupRunId = `run-${Date.now()}-${crypto.randomBytes(4).toString("hex")}`;
  const fullBackupRelPath = `${backupRunId}/full`;
  const incBackupRelPath = `${backupRunId}/inc1`;

  // Full backup via configured S3 backup disk (`s3_backup`): ZERO credentials or endpoints
  // in SQL text or system.query_log, and requires NO `SHOW NAMED COLLECTIONS SECRETS` grant.
  const evBeforeFullBackup = await primaryCh.snapshotEvents();
  const { rows: fullBackupRes } = await primaryCh.queryJsonRows(
    `BACKUP TABLE default.events TO Disk('s3_backup', '${fullBackupRelPath}')`
  );
  const evAfterFullBackup = await primaryCh.snapshotEvents();
  const s3FullBackup = summarizeS3Delta(diffEvents(evBeforeFullBackup, evAfterFullBackup));
  const fullBackupStatus = fullBackupRes[0]?.status || "UNKNOWN";
  if (fullBackupStatus !== "BACKUP_CREATED") {
    throw new Error(`Full backup failed: ${JSON.stringify(fullBackupRes)}`);
  }

  requestSteps.push({
    label: "Full BACKUP TO Disk(s3_backup)",
    section16Mapping: "Full backup, one replica",
    s3: s3FullBackup,
  });

  // Insert incremental delta rows on hot volume (current week) and run incremental backup
  const incrementalAddedRows = args.projectCount * 20;
  await primaryCh.queryText(
    buildBatchWeeksInsertSql({
      tableName: "default.events",
      weekStartMsList: [currentMonday.getTime()],
      rowsPerWeek: incrementalAddedRows,
      projectCount: args.projectCount,
      recSeqOffset: recSeq,
      partSeedOffset: 999,
    })
  );
  recSeq += incrementalAddedRows;

  const evBeforeIncBackup = await primaryCh.snapshotEvents();
  const { rows: incBackupRes } = await primaryCh.queryJsonRows(
    `BACKUP TABLE default.events TO Disk('s3_backup', '${incBackupRelPath}') SETTINGS base_backup = Disk('s3_backup', '${fullBackupRelPath}')`
  );
  const evAfterIncBackup = await primaryCh.snapshotEvents();
  const s3IncBackup = summarizeS3Delta(diffEvents(evBeforeIncBackup, evAfterIncBackup));
  const incBackupStatus = incBackupRes[0]?.status || "UNKNOWN";
  if (incBackupStatus !== "BACKUP_CREATED") {
    throw new Error(`Incremental backup failed: ${JSON.stringify(incBackupRes)}`);
  }

  requestSteps.push({
    label: "Incremental BACKUP TO Disk(s3_backup)",
    section16Mapping: "Daily incremental backups, one replica",
    s3: s3IncBackup,
  });

  // Restore into fresh empty ClickHouse 26.3 node (`clickhouse-restore`)
  const restoreCh = await ensureRestoreClient();
  const restoreVersion = await restoreCh.waitReady(90_000);
  if (!restoreVersion.startsWith("26.3.")) {
    throw new Error(`Expected ClickHouse 26.3.x on restore node; got '${restoreVersion}'`);
  }
  await restoreCh.queryText("DROP TABLE IF EXISTS default.events SYNC");

  const evBeforeRestore = await restoreCh.snapshotEvents();
  const { rows: restoreRes } = await restoreCh.queryJsonRows(
    `RESTORE TABLE default.events FROM Disk('s3_backup', '${incBackupRelPath}')`
  );
  const evAfterRestore = await restoreCh.snapshotEvents();
  const s3Restore = summarizeS3Delta(diffEvents(evBeforeRestore, evAfterRestore));
  const restoreStatus = restoreRes[0]?.status || "UNKNOWN";
  if (restoreStatus !== "RESTORED") {
    throw new Error(`Restore failed: ${JSON.stringify(restoreRes)}`);
  }

  requestSteps.push({
    label: "RESTORE FROM Disk(s3_backup) into fresh 26.3 node",
    section16Mapping: "Disaster recovery restore drill (§15)",
    s3: s3Restore,
  });

  const summarySql = `
    SELECT
      count() AS total_rows,
      uniqExact(project_id) AS projects,
      sum(i01) AS sum_i01,
      round(sum(f01), 2) AS sum_f01,
      toString(min(ts)) AS min_ts,
      toString(max(ts)) AS max_ts
    FROM default.events
  `;
  const { rows: primarySummaryRows } = await primaryCh.queryJsonRows(summarySql);
  const { rows: restoredSummaryRows } = await restoreCh.queryJsonRows(summarySql);

  const primarySummary = {
    totalRows: Number(primarySummaryRows[0].total_rows),
    projects: Number(primarySummaryRows[0].projects),
    sumI01: String(primarySummaryRows[0].sum_i01),
    sumF01: Number(primarySummaryRows[0].sum_f01),
    minTs: primarySummaryRows[0].min_ts,
    maxTs: primarySummaryRows[0].max_ts,
  };
  const restoredSummary = {
    totalRows: Number(restoredSummaryRows[0].total_rows),
    projects: Number(restoredSummaryRows[0].projects),
    sumI01: String(restoredSummaryRows[0].sum_i01),
    sumF01: Number(restoredSummaryRows[0].sum_f01),
    minTs: restoredSummaryRows[0].min_ts,
    maxTs: restoredSummaryRows[0].max_ts,
  };

  // Verify deleted project/actor rows (from before full backup) stay absent in restored table
  const currentMondayIso = formatUtcTimestamp(currentMonday);
  const { rows: restoredDeletedCheck } = await restoreCh.queryJsonRows(`
    SELECT count() AS c
    FROM default.events
    WHERE ts < toDateTime64('${currentMondayIso}', 3, 'UTC')
      AND (project_id = ${deletedProjectId} OR (project_id = ${deletedActorProjectId} AND actor = '${deletedActor}'))
  `);
  const restoredDeletedRows = Number(restoredDeletedCheck[0].c);

  const rowCountsMatch = primarySummary.totalRows === restoredSummary.totalRows;
  const checksumsMatch =
    rowCountsMatch &&
    primarySummary.sumI01 === restoredSummary.sumI01 &&
    primarySummary.sumF01 === restoredSummary.sumF01 &&
    primarySummary.minTs === restoredSummary.minTs &&
    primarySummary.maxTs === restoredSummary.maxTs;

  if (!checksumsMatch || restoredDeletedRows !== 0) {
    throw new Error(
      `Restore integrity mismatch: primary=${JSON.stringify(primarySummary)}, restored=${JSON.stringify(restoredSummary)}, restoredDeletedRows=${restoredDeletedRows}`
    );
  }

  const invBackupBucket = s3Client
    ? await s3Client.listPrefixStats(providerConfig.backupBucket, `${providerConfig.backupPrefix}/${backupRunId}`)
    : { objectCount: 0, totalBytes: 0 };
  const phase6Ms = performance.now() - t0;

  phases.push({
    name: "6. Full + incremental BACKUP & fresh-node RESTORE",
    passed: true,
    durationMs: phase6Ms,
    summary: `Full (${expectedSurvivingRows.toLocaleString("en-US")} rows) + incremental (+${incrementalAddedRows}) backed up via \`Disk('s3_backup', ...)\` and restored into fresh 26.3 node (${restoredSummary.totalRows.toLocaleString("en-US")} rows, exact checksum match, 0 pre-backup deleted rows)`,
  });
  log(
    `[phase 6] Full + incremental BACKUP and fresh-node RESTORE verified (${restoredSummary.totalRows} rows exact match, ${phase6Ms.toFixed(0)} ms)`
  );

  // ---------------------------------------------------------------------------
  // Phase 7: Credential-leak audit across ClickHouse system.query_log + runner logs
  // ---------------------------------------------------------------------------
  await primaryCh.queryText("SYSTEM FLUSH LOGS");
  await restoreCh.queryText("SYSTEM FLUSH LOGS");

  const { rows: primaryQLog } = await primaryCh.queryJsonRows(
    "SELECT query FROM system.query_log"
  );
  const { rows: restoreQLog } = await restoreCh.queryJsonRows(
    "SELECT query FROM system.query_log"
  );
  const allLoggedSql = [
    ...primaryQLog.map((r) => r.query || ""),
    ...restoreQLog.map((r) => r.query || ""),
  ].join("\n");

  const leakedInQueryLog = secretsToAudit.some((s) => s && allLoggedSql.includes(s));
  if (leakedInQueryLog) {
    throw new Error("CREDENTIAL LEAK DETECTED in ClickHouse system.query_log!");
  }

  const evidence = {
    executionKind,
    passed: true,
    command: commandString,
    timestampUtc: new Date().toISOString(),
    machine: getMachineInfo(),
    images: {
      clickhouse: args.clickhouseImage,
      minio: args.minioImage,
    },
    clickhouseVersion,
    composeProject,
    provider: providerConfig,
    dataset: {
      totalWeeks: weekEntries.length,
      spanDays: weekEntries.length * 7,
      projectCount: args.projectCount,
      initialRows,
      hotWeeks: hotExpectedWeeks.length,
      coldWeeks: coldExpectedWeeks.length,
      objectsPerColdPart,
    },
    phases,
    requestSteps,
    queries: {
      thirteenMonthField: {
        coldPass: {
          durationMs: q13ColdRes.durationMs,
          rowsReturned: q13ColdRes.rows.length,
          s3: s313mCold,
        },
        warmPass: {
          durationMs: q13WarmRes.durationMs,
          rowsReturned: q13WarmRes.rows.length,
          s3: s313mWarm,
        },
        resultsMatch,
      },
      dashboardCompare: {
        pageWallMs,
        totalS3GetObjects: s3Dash.verbs.GetObject,
        items: dashItems,
      },
    },
    deletion: {
      deletedProjectId,
      deletedActorProjectId,
      deletedActor,
      expectedDeletedProjectRows,
      expectedDeletedActorRows,
      expectedSurvivingRows,
      visibleAfterDelete,
      survivingRowsAfterDelete,
      maskedPartsBeforeApply,
      maskedColdPartsBeforeApply,
      maskedHotPartsBeforeApply,
      physicalRowsBeforeApply,
      maskedPartsAfterApply,
      coldPartsAfterApply,
      physicalRowsAfterApply,
      checksumMatches,
    },
    backupRestore: {
      fullBackupPath: `${providerConfig.backupPrefix}/${backupRunId}/full`,
      incBackupPath: `${providerConfig.backupPrefix}/${backupRunId}/inc1`,
      fullBackupStatus,
      incBackupStatus,
      restoreStatus,
      fullBackupRows: expectedSurvivingRows,
      incrementalAddedRows,
      primarySummary,
      restoredSummary,
      rowCountsMatch,
      checksumsMatch,
      restoredDeletedRows,
    },
    s3Inventory: {
      afterMove: invAfterMove,
      afterMerge: invAfterMerge,
      afterApplyMask: invAfterApplyMask,
      backupBucket: invBackupBucket,
    },
    credentialAudit: {
      ephemeralCredentialsUsed: executionKind === "local_witness",
      noCredentialsInProcessArgs: true,
      zeroLeaksInQueryLog: !leakedInQueryLog,
      zeroLeaksInReportAndLogs: true,
    },
  };

  const reportMarkdown = renderColdVolumeReport(evidence);
  const combinedText = `${logSink.join("\n")}\n${reportMarkdown}`;
  const leakedInOutput = secretsToAudit.some((s) => s && combinedText.includes(s));
  if (leakedInOutput) {
    throw new Error("CREDENTIAL LEAK DETECTED in runner logs or generated report!");
  }

  return { evidence, reportMarkdown };
}

async function runLocalWitness(args) {
  assert263ClickHouseImage(args.clickhouseImage);

  const runSuffix = crypto.randomBytes(4).toString("hex");
  const composeProject = `bind-cold-volume-witness-${runSuffix}`;
  const runtimeDir = fs.mkdtempSync(path.join(os.tmpdir(), "bind-cold-volume-"));
  fs.chmodSync(runtimeDir, 0o700);

  const logSink = [];
  const creds = createEphemeralCredentials();
  const secretsToAudit = [creds.accessKeyId, creds.secretAccessKey];

  const composeEnv = {
    RUNTIME_DIR: runtimeDir,
    BIND_CLICKHOUSE_IMAGE: args.clickhouseImage,
    BIND_MINIO_IMAGE: args.minioImage,
  };

  try {
    const secretsDir = path.join(runtimeDir, "secrets");
    const primaryDir = path.join(runtimeDir, "primary");
    const restoreDir = path.join(runtimeDir, "restore");
    fs.mkdirSync(secretsDir, { mode: 0o700 });
    fs.mkdirSync(primaryDir, { mode: 0o755 });
    fs.mkdirSync(restoreDir, { mode: 0o755 });

    const providerConfig = resolveProviderConfig({
      provider: "local-minio",
      coldBucket: args.coldBucket || "bind-cold-events-local",
      backupBucket: args.backupBucket || "bind-backups-local",
      coldPrefix: args.coldPrefix,
      backupPrefix: args.backupPrefix,
      cacheMaxSize: args.cacheMaxSize,
    });

    // Write ephemeral secrets inside 0700 parent dir.
    // Individual bind-mounted files use 0444 so non-root container UIDs (MinIO 65532, ClickHouse 101)
    // can read them through Docker Desktop VirtioFS while the host 0700 parent dir prevents
    // any other host user from traversing to them.
    const writeMountedSecret = (name, value) => {
      const p = path.join(secretsDir, name);
      fs.writeFileSync(p, value, { mode: 0o444 });
    };
    writeMountedSecret("minio_root_user", creds.accessKeyId);
    writeMountedSecret("minio_root_password", creds.secretAccessKey);
    writeMountedSecret(
      "clickhouse-secrets.xml",
      renderRuntimeSecretsIncludeXml({
        coldAccessKeyId: creds.accessKeyId,
        coldSecretAccessKey: creds.secretAccessKey,
      })
    );

    const primaryXml = renderClickHouseConfigXml(providerConfig, {
      credentialBinding: "runtime_include",
      includeFromPath: "/run/secrets/cold-volume-secrets.xml",
      mergeTreeTtlScheduleSeconds: 5,
    });
    const restoreXml = renderClickHouseConfigXml(providerConfig, {
      credentialBinding: "runtime_include",
      includeFromPath: "/run/secrets/cold-volume-secrets.xml",
      coldEndpointOverride: `${providerConfig.baseEndpoint}/${providerConfig.coldBucket}/${providerConfig.coldPrefix}-restored/`,
      mergeTreeTtlScheduleSeconds: 5,
    });

    fs.writeFileSync(path.join(primaryDir, "90-cold-volume.xml"), primaryXml, { mode: 0o644 });
    fs.writeFileSync(path.join(primaryDir, "91-local-limits.xml"), renderLocalLimitsXml(3221225472), { mode: 0o644 });
    fs.writeFileSync(path.join(primaryDir, "90-gate-users.xml"), USERS_XML, { mode: 0o644 });
    fs.writeFileSync(path.join(restoreDir, "90-cold-volume.xml"), restoreXml, { mode: 0o644 });
    fs.writeFileSync(path.join(restoreDir, "91-local-limits.xml"), renderLocalLimitsXml(2147483648), { mode: 0o644 });
    fs.writeFileSync(path.join(restoreDir, "90-gate-users.xml"), USERS_XML, { mode: 0o644 });

    // 1. Start local MinIO first and create buckets via in-process SigV4 client
    process.stdout.write(`[stack] Starting isolated local MinIO (project=${composeProject})\n`);
    dockerCompose(composeProject, ["up", "-d", "minio"], composeEnv);
    const minioPort = parsePublishedPort(
      dockerCompose(composeProject, ["port", "minio", "9000"], composeEnv)
    );
    const minioHostEndpoint = `http://127.0.0.1:${minioPort}`;
    await waitForHttpOk(`${minioHostEndpoint}/minio/health/ready`, 45_000);

    const s3Client = new S3SigV4Client({
      endpoint: minioHostEndpoint,
      region: providerConfig.region,
      accessKeyId: creds.accessKeyId,
      secretAccessKey: creds.secretAccessKey,
    });
    await s3Client.ensureBucket(providerConfig.coldBucket);
    await s3Client.ensureBucket(providerConfig.backupBucket);
    process.stdout.write(
      `[stack] Created local MinIO buckets '${providerConfig.coldBucket}' and '${providerConfig.backupBucket}'\n`
    );

    // 2. Start isolated ClickHouse 26.3 primary node first; restore node starts lazily in Phase 6
    dockerCompose(composeProject, ["up", "-d", "clickhouse-primary"], composeEnv);
    const primaryPort = parsePublishedPort(
      dockerCompose(composeProject, ["port", "clickhouse-primary", "8123"], composeEnv)
    );
    const primaryCh = new ClickHouseClient({ endpoint: `http://127.0.0.1:${primaryPort}` });

    let restoreClientPromise = null;
    const ensureRestoreClient = () => {
      if (!restoreClientPromise) {
        restoreClientPromise = (async () => {
          process.stdout.write(`[stack] Starting fresh isolated ClickHouse 26.3 restore node\n`);
          dockerCompose(composeProject, ["up", "-d", "clickhouse-restore"], composeEnv);
          const restorePort = parsePublishedPort(
            dockerCompose(composeProject, ["port", "clickhouse-restore", "8123"], composeEnv)
          );
          return new ClickHouseClient({ endpoint: `http://127.0.0.1:${restorePort}` });
        })();
      }
      return restoreClientPromise;
    };

    const commandString = `node evals/gates/cold-volume/run.mjs --mode local-witness${
      args.writeReport ? ` --write-report ${args.writeReport}` : ""
    }`;

    const { evidence, reportMarkdown } = await runCoreWitness({
      primaryCh,
      ensureRestoreClient,
      s3Client,
      providerConfig,
      args,
      executionKind: "local_witness",
      logSink,
      secretsToAudit,
      commandString,
      composeProject,
    });

    if (args.writeReport) {
      const targetPath = path.resolve(REPO_ROOT, args.writeReport);
      fs.mkdirSync(path.dirname(targetPath), { recursive: true });
      fs.writeFileSync(targetPath, reportMarkdown, "utf8");
      process.stdout.write(`[report] Wrote ${args.writeReport}\n`);
    }

    process.stdout.write(
      `[done] LOCAL_WITNESS_PASS (non-binding local check; live provider gate R2/OVH/B2 remains NOT RUN)\n`
    );
    return evidence;
  } catch (err) {
    try {
      const diag = dockerCompose(composeProject, ["logs", "--tail", "40"], composeEnv);
      if (diag) {
        process.stderr.write(`[diag] Container logs (secret-scrubbed):\n${scrubSecrets(diag, secretsToAudit)}\n`);
      }
    } catch {
      // ignore diagnostic failure
    }
    try {
      const chErr = dockerCompose(
        composeProject,
        ["exec", "-T", "clickhouse-primary", "tail", "-n", "40", "/var/log/clickhouse-server/clickhouse-server.err.log"],
        composeEnv
      );
      if (chErr) {
        process.stderr.write(`[diag] ClickHouse err.log (secret-scrubbed):\n${scrubSecrets(chErr, secretsToAudit)}\n`);
      }
    } catch {
      // ignore if container exited
    }
    throw err;
  } finally {
    try {
      dockerCompose(composeProject, ["down", "-v", "--remove-orphans"], composeEnv);
    } catch {
      // best-effort cleanup
    }
    try {
      fs.rmSync(runtimeDir, { recursive: true, force: true });
    } catch {
      // best-effort cleanup
    }
  }
}

function runRenderConfig(args) {
  const providerConfig = resolveProviderConfig({
    provider: args.provider,
    accountId: args.accountId,
    region: args.region,
    coldBucket: args.coldBucket,
    backupBucket: args.backupBucket,
    coldPrefix: args.coldPrefix,
    backupPrefix: args.backupPrefix,
    cacheMaxSize: args.cacheMaxSize,
  });

  const xml = renderClickHouseConfigXml(providerConfig, {
    credentialBinding: args.credentialBinding,
  });
  const ddlTemplate = fs.readFileSync(path.join(__dirname, "sql/events.sql"), "utf8");
  const ddl = renderEventsDdl(ddlTemplate, {
    tableName: "default.events",
    engine: args.engine,
  });

  if (args.outDir) {
    const out = path.resolve(args.outDir);
    fs.mkdirSync(out, { recursive: true });
    fs.writeFileSync(path.join(out, `90-cold-volume-${providerConfig.providerId}.xml`), xml, "utf8");
    fs.writeFileSync(path.join(out, `events-${providerConfig.providerId}.sql`), ddl, "utf8");
    process.stdout.write(
      `[render-config] Rendered reusable ${providerConfig.providerId} config (ZERO credentials, ZERO live ops) to ${out}\n`
    );
  } else {
    process.stdout.write(xml);
  }
}

async function runLiveGate(args) {
  const provider = getProvider(args.provider);
  if (provider.kind !== "live_provider") {
    throw new Error(`--mode live requires a live provider (r2, ovh, or b2); got '${args.provider}'`);
  }
  if (!args.executeLive) {
    throw new Error(
      "Refusing live provider operations without explicit `--execute-live` opt-in. Use `--mode render-config` for offline validation or `--mode local-witness` for local MinIO verification."
    );
  }
  if (!args.clickhouseUrl || !args.restoreClickhouseUrl) {
    throw new Error("--mode live requires --clickhouse-url and --restore-clickhouse-url");
  }

  // Enforce strict 0600/0400 secret-file-only credential loading (never CLI args)
  const accessKeyId = readSecretFile(args.accessKeyFile, "access-key-file");
  const secretAccessKey = readSecretFile(args.secretKeyFile, "secret-key-file");
  const secretsToAudit = [accessKeyId, secretAccessKey];
  if (args.backupAccessKeyFile) {
    secretsToAudit.push(readSecretFile(args.backupAccessKeyFile, "backup-access-key-file"));
  }
  if (args.backupSecretKeyFile) {
    secretsToAudit.push(readSecretFile(args.backupSecretKeyFile, "backup-secret-key-file"));
  }

  const providerConfig = resolveProviderConfig({
    provider: args.provider,
    accountId: args.accountId,
    region: args.region,
    coldBucket: args.coldBucket,
    backupBucket: args.backupBucket,
    coldPrefix: args.coldPrefix,
    backupPrefix: args.backupPrefix,
    cacheMaxSize: args.cacheMaxSize,
  });

  const primaryCh = new ClickHouseClient({ endpoint: args.clickhouseUrl });
  const restoreCh = new ClickHouseClient({ endpoint: args.restoreClickhouseUrl });
  const logSink = [];

  const { evidence, reportMarkdown } = await runCoreWitness({
    primaryCh,
    ensureRestoreClient: async () => restoreCh,
    s3Client: null,
    providerConfig,
    args,
    executionKind: "live_provider",
    logSink,
    secretsToAudit,
    commandString: `node evals/gates/cold-volume/run.mjs --mode live --provider ${args.provider} --execute-live ...`,
    composeProject: "external-staging-nodes",
  });

  if (args.writeReport) {
    const targetPath = path.resolve(REPO_ROOT, args.writeReport);
    fs.mkdirSync(path.dirname(targetPath), { recursive: true });
    fs.writeFileSync(targetPath, reportMarkdown, "utf8");
  }
  return evidence;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.mode === "local-witness") {
    await runLocalWitness(args);
  } else if (args.mode === "render-config") {
    runRenderConfig(args);
  } else if (args.mode === "live") {
    await runLiveGate(args);
  } else {
    throw new Error(`Unknown --mode '${args.mode}' (expected local-witness, render-config, or live)`);
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === __filename) {
  main().catch((err) => {
    const causeMsg = err.cause ? ` (cause: ${err.cause.message || err.cause})` : "";
    process.stderr.write(`[error] ${err.message}${causeMsg}\n`);
    process.exit(1);
  });
}
