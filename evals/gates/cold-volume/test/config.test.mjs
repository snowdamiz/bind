import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { LIVE_PROVIDER_ORDER, resolveProviderConfig } from "../lib/providers.mjs";
import {
  readSecretFile,
  renderClickHouseConfigXml,
  renderEventsDdl,
  renderRuntimeSecretsIncludeXml,
} from "../lib/config-render.mjs";
import { summarizeS3Delta } from "../lib/clickhouse.mjs";
import { renderColdVolumeReport } from "../lib/report.mjs";
import { parseArgs } from "../run.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const EVENTS_SQL = fs.readFileSync(path.join(__dirname, "../sql/events.sql"), "utf8");

test("live provider priority order matches §6 and §21 (r2 -> ovh -> b2)", () => {
  assert.deepEqual(LIVE_PROVIDER_ORDER, ["r2", "ovh", "b2"]);
});

test("Cloudflare R2 config enforces us jurisdiction, region=auto, zero-copy disabled, and zero inline credentials", () => {
  const cfg = resolveProviderConfig({
    provider: "r2",
    accountId: "a1b2c3d4e5f60718293a4b5c6d7e8f90",
    coldBucket: "bind-cold-us",
    backupBucket: "bind-backups-us",
    cacheMaxSize: "64Gi",
  });

  assert.equal(cfg.kind, "live_provider");
  assert.equal(cfg.canSelectLaunchProvider, true);
  assert.equal(cfg.canChangePricing, true);
  assert.equal(cfg.region, "auto");
  assert.equal(
    cfg.coldEndpoint,
    "https://a1b2c3d4e5f60718293a4b5c6d7e8f90.us.r2.cloudflarestorage.com/bind-cold-us/events-cold/"
  );

  const xml = renderClickHouseConfigXml(cfg, { credentialBinding: "systemd_include" });
  assert.match(xml, /<allow_remote_fs_zero_copy_replication>0<\/allow_remote_fs_zero_copy_replication>/);
  assert.match(xml, /<send_metadata>false<\/send_metadata>/);
  assert.match(xml, /<include_from>\/run\/credentials\/clickhouse-server\.service\/cold-volume-secrets\.xml<\/include_from>/);
  assert.match(xml, /<access_key_id incl="bind_cold_s3_access_key_id"\/>/);
  assert.match(xml, /<secret_access_key incl="bind_cold_s3_secret_access_key"\/>/);
  assert.match(xml, /<bind_cold_backup>/);
  assert.match(xml, /<max_size>64Gi<\/max_size>/);
  assert.match(xml, /<s3_backup>[\s\S]*?<type>s3_plain<\/type>/);

  // Reject non-US R2 endpoint
  assert.throws(
    () =>
      resolveProviderConfig({
        provider: "r2",
        endpoint: "https://a1b2c3d4e5f60718293a4b5c6d7e8f90.eu.r2.cloudflarestorage.com",
      }),
    /us.*jurisdiction/i
  );
});

test("OVHcloud US config validates US endpoints and renders reusable XML", () => {
  const cfg = resolveProviderConfig({
    provider: "ovh",
    region: "us-east-va",
  });
  assert.equal(cfg.coldEndpoint, "https://s3.us-east-va.io.cloud.ovh.us/bind-cold-events-ovh-us/events-cold/");
  const xml = renderClickHouseConfigXml(cfg, { credentialBinding: "env_ref" });
  assert.match(xml, /from_env="BIND_COLD_S3_ACCESS_KEY_ID"/);
  assert.match(xml, /from_env="BIND_BACKUP_S3_SECRET_ACCESS_KEY"/);

  assert.throws(
    () => resolveProviderConfig({ provider: "ovh", region: "gra" }),
    /OVHcloud US region/i
  );
});

test("Backblaze B2 config validates US regions and renders reusable XML", () => {
  const cfg = resolveProviderConfig({
    provider: "b2",
    region: "us-east-005",
  });
  assert.equal(cfg.coldEndpoint, "https://s3.us-east-005.backblazeb2.com/bind-cold-events-b2-us/events-cold/");
  const xml = renderClickHouseConfigXml(cfg, { credentialBinding: "systemd_include" });
  assert.match(xml, /s3\.us-east-005\.backblazeb2\.com/);

  assert.throws(
    () => resolveProviderConfig({ provider: "b2", region: "eu-central-003" }),
    /Invalid 'region'/i
  );
});

test("local-minio provider is explicitly non-binding and cannot select provider or change pricing", () => {
  const cfg = resolveProviderConfig({ provider: "local-minio" });
  assert.equal(cfg.kind, "local_witness");
  assert.equal(cfg.canSelectLaunchProvider, false);
  assert.equal(cfg.canChangePricing, false);
  assert.throws(
    () => resolveProviderConfig({ provider: "local-minio", endpoint: "https://example.com" }),
    /http:/i
  );
});

test("CLI parser rejects secret flags in process arguments", () => {
  for (const badFlag of ["--access-key", "--secret-key", "--secret-access-key", "--access-key-id"]) {
    assert.throws(
      () => parseArgs(["--mode", "live", badFlag, "should-be-rejected"]),
      /NEVER accepted via process arguments/
    );
  }
});

test("readSecretFile rejects permissive permissions and reads 0600 files cleanly", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bind-secret-test-"));
  try {
    const loose = path.join(dir, "loose");
    fs.writeFileSync(loose, "not-allowed\n", { mode: 0o644 });
    assert.throws(() => readSecretFile(loose, "test"), /permissive mode/i);

    const strict = path.join(dir, "strict");
    fs.writeFileSync(strict, "ok-secret-value\n", { mode: 0o600 });
    assert.equal(readSecretFile(strict, "test"), "ok-secret-value");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("events.sql renders §6 schema with weekly partitions, 60d cold TTL, and hot_cold policy", () => {
  const ddl = renderEventsDdl(EVENTS_SQL, {
    tableName: "default.events",
    engine: "ReplicatedMergeTree",
  });
  assert.match(ddl, /PARTITION BY toMonday\(ts\)/);
  assert.match(ddl, /ORDER BY \(project_id, event_id, ts\)/);
  assert.match(ddl, /TTL toDateTime\(ts\) \+ INTERVAL 60 DAY TO VOLUME 'cold'/);
  assert.match(ddl, /toDateTime\(ts\) \+ toIntervalDay\(retention_days\) DELETE/);
  assert.match(ddl, /SETTINGS storage_policy = 'hot_cold'/);
  assert.match(ddl, /s24 String/);
  assert.match(ddl, /i12 Nullable\(Int64\)/);
  assert.match(ddl, /f12 Nullable\(Float64\)/);
  assert.match(ddl, /b04 Nullable\(Bool\)/);
  assert.match(ddl, /t04 Nullable\(DateTime64\(3, 'UTC'\)\)/);
});

test("summarizeS3Delta avoids double counting DiskS3* and classifies Class A vs Class B accurately", () => {
  const summary = summarizeS3Delta({
    S3PutObject: 100,
    DiskS3PutObject: 100,
    S3UploadPart: 20,
    S3ListObjects: 5,
    S3GetObject: 40,
    DiskS3GetObject: 40,
    S3HeadObject: 10,
    S3DeleteObjects: 3,
    CachedReadBufferReadFromCacheHits: 12,
    CachedReadBufferReadFromCacheMisses: 4,
  });
  assert.equal(summary.classA, 125);
  assert.equal(summary.classB, 50);
  assert.equal(summary.deleteRequests, 3);
  assert.equal(summary.cache.hits, 12);
  assert.equal(summary.cache.misses, 4);
});

test("local witness report separates local check from live provider gate and forbids provider/pricing changes", () => {
  const md = renderColdVolumeReport({
    executionKind: "local_witness",
    passed: true,
    command: "node evals/gates/cold-volume/run.mjs --mode local-witness",
    timestampUtc: "2026-11-26T00:00:00.000Z",
    machine: { platform: "darwin", arch: "arm64", cpuCount: 10, cpuModel: "Apple", totalMemoryGiB: "32.0" },
    images: { clickhouse: "clickhouse/clickhouse-server:26.3.72.6", minio: "cgr.dev/chainguard/minio" },
    clickhouseVersion: "26.3.72.6",
    composeProject: "bind-cold-volume-witness-test",
    provider: resolveProviderConfig({ provider: "local-minio" }),
    dataset: { totalWeeks: 56, spanDays: 392, projectCount: 24, initialRows: 1000, hotWeeks: 8, coldWeeks: 46, objectsPerColdPart: 200 },
    phases: [],
    requestSteps: [],
    queries: {
      thirteenMonthField: {
        coldPass: { durationMs: 10, rowsReturned: 1, s3: summarizeS3Delta({}) },
        warmPass: { durationMs: 2, rowsReturned: 1, s3: summarizeS3Delta({}) },
        resultsMatch: true,
      },
      dashboardCompare: { pageWallMs: 5, totalS3GetObjects: 0, items: [] },
    },
    deletion: {
      deletedProjectId: 7,
      deletedActorProjectId: 3,
      deletedActor: "actor_0001",
      expectedDeletedProjectRows: 10,
      expectedDeletedActorRows: 2,
      expectedSurvivingRows: 988,
      visibleAfterDelete: 0,
      survivingRowsAfterDelete: 988,
      maskedPartsBeforeApply: 50,
      maskedColdPartsBeforeApply: 42,
      maskedHotPartsBeforeApply: 8,
      physicalRowsBeforeApply: 1000,
      maskedPartsAfterApply: 0,
      coldPartsAfterApply: 42,
      physicalRowsAfterApply: 988,
      checksumMatches: true,
    },
    backupRestore: {
      fullBackupPath: "events-backups/r/full",
      incBackupPath: "events-backups/r/inc1",
      fullBackupStatus: "BACKUP_CREATED",
      incBackupStatus: "BACKUP_CREATED",
      restoreStatus: "RESTORED",
      fullBackupRows: 988,
      incrementalAddedRows: 12,
      primarySummary: { totalRows: 1000 },
      restoredSummary: { totalRows: 1000 },
      rowCountsMatch: true,
      checksumsMatch: true,
      restoredDeletedRows: 0,
    },
    s3Inventory: {
      afterMove: { objectCount: 10, totalBytes: 100 },
      afterMerge: { objectCount: 8, totalBytes: 90 },
      afterApplyMask: { objectCount: 8, totalBytes: 85 },
      backupBucket: { objectCount: 12, totalBytes: 120 },
    },
    credentialAudit: {
      ephemeralCredentialsUsed: true,
      noCredentialsInProcessArgs: true,
      zeroLeaksInQueryLog: true,
      zeroLeaksInReportAndLogs: true,
    },
  });

  assert.match(md, /NOT RUN \/ PENDING/);
  assert.match(md, /cannot\*\* select a launch provider/);
  assert.match(md, /cannot\*\* change the \$0\.50 candidate price list/);
  assert.match(md, /LOCAL_WITNESS_PASS/);
});

test("runtime secrets XML escapes XML special characters cleanly", () => {
  const xml = renderRuntimeSecretsIncludeXml({
    coldAccessKeyId: "ak&<test>",
    coldSecretAccessKey: "sk'\"&secret",
  });
  assert.match(xml, /ak&amp;&lt;test&gt;/);
  assert.match(xml, /sk&apos;&quot;&amp;secret/);
});
