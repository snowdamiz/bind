import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

import {
  DEFAULT_CLICKHOUSE_IMAGE,
  PINNED_CLICKHOUSE_LINE,
  assertPinnedClickHouseImage,
  assertPinnedClickHouseVersion,
  parseCliArgs,
  redactSecrets,
  renderBackupSql,
  renderClickHouseServerConfigXml,
  renderClickHouseUsersConfigXml,
  resolveTargetConfig,
} from './config.mjs';
import { computeVerdict } from './harness.mjs';

const execFileAsync = promisify(execFile);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const RUN_SCRIPT = path.join(HERE, 'run.mjs');

test('ClickHouse 26.3 LTS version pinning accepts 26.3 tags and rejects other lines', () => {
  assert.equal(assertPinnedClickHouseImage(DEFAULT_CLICKHOUSE_IMAGE), DEFAULT_CLICKHOUSE_IMAGE);
  assert.equal(
    assertPinnedClickHouseImage('clickhouse/clickhouse-server:26.3.71.3-alpine'),
    'clickhouse/clickhouse-server:26.3.71.3-alpine',
  );
  assert.equal(assertPinnedClickHouseVersion('26.3.72.6'), '26.3.72.6');

  assert.throws(() => assertPinnedClickHouseImage('clickhouse/clickhouse-server:26.11.3.10'), /26\.3/);
  assert.throws(() => assertPinnedClickHouseImage('clickhouse/clickhouse-server:25.8.2.1'), /26\.3/);
  assert.throws(() => assertPinnedClickHouseImage('clickhouse/clickhouse-server:latest'), /26\.3/);
  assert.throws(() => assertPinnedClickHouseImage('clickhouse/clickhouse-server'), /26\.3/);
  assert.throws(() => assertPinnedClickHouseVersion('26.11.3.10'), /26\.3/);
  assert.equal(PINNED_CLICKHOUSE_LINE, '26.3');
});

test('MinIO target resolves offline disposable configuration with strict multipart defaults', () => {
  const res = resolveTargetConfig({ target: 'minio', runId: '20261126T000000Z-abc123' }, {});
  assert.equal(res.ok, true);
  assert.equal(res.config.isRemote, false);
  assert.equal(res.config.bucket, 'backups');
  assert.equal(res.config.strictUploadPartSize, 5_242_880);
  assert.equal(res.config.allowS3NativeCopy, false);
  assert.match(res.config.fullUrl, /^http:\/\/bind-backup-minio-.*:9000\/backups\/backup-gate\/.*\/full$/);
});

test('R2 target discloses missing live credentials and enforces us jurisdiction', () => {
  const missing = resolveTargetConfig({ target: 'r2', runId: 'run-1' }, {});
  assert.equal(missing.ok, false);
  assert.ok(missing.missingEnv.includes('R2_ACCOUNT_ID (or R2_S3_ENDPOINT)'));
  assert.ok(missing.missingEnv.includes('R2_BUCKET'));
  assert.ok(missing.missingEnv.includes('R2_ACCESS_KEY_ID'));
  assert.ok(missing.missingEnv.includes('R2_SECRET_ACCESS_KEY'));

  const wrongJurisdiction = resolveTargetConfig(
    { target: 'r2', runId: 'run-1' },
    {
      R2_ACCOUNT_ID: 'acct123456',
      R2_JURISDICTION: 'eu',
      R2_BUCKET: 'backups',
      R2_ACCESS_KEY_ID: 'dummy-key-id',
      R2_SECRET_ACCESS_KEY: 'dummy-secret-value',
    },
  );
  assert.equal(wrongJurisdiction.ok, false);
  assert.match(wrongJurisdiction.errors.join(' '), /US jurisdiction/i);

  const valid = resolveTargetConfig(
    { target: 'r2', runId: 'run-1' },
    {
      R2_ACCOUNT_ID: 'acct123456',
      R2_BUCKET: 'backups',
      R2_ACCESS_KEY_ID: 'dummy-key-id',
      R2_SECRET_ACCESS_KEY: 'dummy-secret-value',
      R2_DISABLE_CHECKSUM: '1',
    },
  );
  assert.equal(valid.ok, true);
  assert.equal(valid.config.region, 'auto');
  assert.equal(valid.config.isRemote, true);
  assert.equal(valid.config.endpoint, 'https://acct123456.us.r2.cloudflarestorage.com');
  assert.equal(valid.config.strictUploadPartSize, 16_777_216);
  assert.equal(valid.config.disableChecksum, true);
});

test('OVHcloud fallback target validates required env vars and https endpoint', () => {
  const missing = resolveTargetConfig({ target: 'ovh', runId: 'run-2' }, {});
  assert.equal(missing.ok, false);
  assert.ok(missing.missingEnv.includes('OVH_S3_ENDPOINT'));
  assert.ok(missing.missingEnv.includes('OVH_S3_REGION'));

  const valid = resolveTargetConfig(
    { target: 'ovh', runId: 'run-2' },
    {
      OVH_S3_ENDPOINT: 'https://s3.us-east-va.io.cloud.ovh.us',
      OVH_S3_REGION: 'us-east-va',
      OVH_S3_BUCKET: 'bind-backups',
      OVH_S3_ACCESS_KEY_ID: 'dummy-ovh-key',
      OVH_S3_SECRET_ACCESS_KEY: 'dummy-ovh-secret',
    },
  );
  assert.equal(valid.ok, true);
  assert.equal(valid.config.isRemote, true);
  assert.equal(valid.config.region, 'us-east-va');
  assert.equal(
    valid.config.incrementalUrl,
    'https://s3.us-east-va.io.cloud.ovh.us/bind-backups/backup-gate/run-2/incremental',
  );
});

test('XML redaction and named-collection SQL keep secrets out of logs and queries', () => {
  const fakeKey = 'TEST_FAKE_ACCESS_KEY_999';
  const fakeSecret = 'TEST_FAKE_SECRET_KEY_888';
  const { config } = resolveTargetConfig(
    { target: 'r2', runId: 'run-3' },
    {
      R2_ACCOUNT_ID: 'acct999999',
      R2_BUCKET: 'backups',
      R2_ACCESS_KEY_ID: fakeKey,
      R2_SECRET_ACCESS_KEY: fakeSecret,
    },
  );

  const redactedXml = renderClickHouseServerConfigXml(config, { redact: true });
  assert.equal(redactedXml.includes(fakeKey), false);
  assert.equal(redactedXml.includes(fakeSecret), false);
  assert.equal(redactedXml.includes('acct999999'), false);
  assert.match(redactedXml, /<region>auto<\/region>/);
  assert.match(redactedXml, /<allow_s3_native_copy>false<\/allow_s3_native_copy>/);

  const usersXml = renderClickHouseUsersConfigXml(config);
  assert.match(usersXml, /<s3_strict_upload_part_size>16777216<\/s3_strict_upload_part_size>/);
  assert.match(usersXml, /<enable_full_text_index>1<\/enable_full_text_index>/);

  const sql = renderBackupSql('bind_backup_gate');
  assert.equal(sql.fullBackup.includes(fakeKey), false);
  assert.equal(sql.fullBackup.includes(fakeSecret), false);
  assert.match(sql.fullBackup, /TO S3\(bind_backup_full\)/);
  assert.match(sql.incrementalBackup, /base_backup = S3\(bind_backup_full\)/);
  assert.match(sql.restoreFull, /RESTORE DATABASE bind_backup_gate AS bind_backup_gate_full FROM S3\(bind_backup_full\)/);
  assert.match(sql.restoreIncremental, /RESTORE DATABASE bind_backup_gate FROM S3\(bind_backup_incr\)/);

  const scrubbed = redactSecrets(`key=${fakeKey} sec=${fakeSecret}`, [fakeKey, fakeSecret]);
  assert.equal(scrubbed, 'key=<REDACTED> sec=<REDACTED>');
});

test('Verdict distinguishes local MinIO PASS from live R2 PASS', () => {
  const local = computeVerdict('minio', true);
  assert.equal(local.localExecutionStatus, 'PASS');
  assert.equal(local.overallGateStatus, 'PENDING_LIVE_ENDPOINT');
  assert.match(local.summaryLine, /LIVE GATE PENDING/);

  const r2 = computeVerdict('r2', true);
  assert.equal(r2.overallGateStatus, 'PASS');

  const ovh = computeVerdict('ovh', true);
  assert.equal(ovh.overallGateStatus, 'PASS_FALLBACK_OVH');
});

test('CLI parseCliArgs validates scales, overrides, and rejects invalid flags', () => {
  const parsed = parseCliArgs([
    '--target',
    'minio',
    '--scale',
    'smoke',
    '--logs-phase1',
    '1234',
    '--dry-run',
  ]);
  assert.equal(parsed.target, 'minio');
  assert.equal(parsed.workload.logsPhase1, 1234);
  assert.equal(parsed.workload.eventsPhase1, 20_000);
  assert.equal(parsed.dryRun, true);

  assert.throws(() => parseCliArgs(['--target', 'gcs']), /Invalid --target/);
  assert.throws(() => parseCliArgs(['--clickhouse-image', 'clickhouse/clickhouse-server:25.3']), /26\.3/);
});

test('CLI refuses remote writes without --allow-remote-write and discloses missing R2/OVH endpoints', async () => {
  // 1. Missing live R2 credentials exits 2 with explicit disclosure and zero network calls.
  await assert.rejects(
    () =>
      execFileAsync(process.execPath, [RUN_SCRIPT, '--target', 'r2'], {
        env: { PATH: process.env.PATH },
      }),
    (err) => {
      assert.equal(err.code, 2);
      assert.match(err.stderr, /Missing live Cloudflare R2 configuration/);
      assert.match(err.stderr, /No remote requests were made/);
      return true;
    },
  );

  // 2. Missing live OVH credentials exits 2 with explicit disclosure.
  await assert.rejects(
    () =>
      execFileAsync(process.execPath, [RUN_SCRIPT, '--target', 'ovh'], {
        env: { PATH: process.env.PATH },
      }),
    (err) => {
      assert.equal(err.code, 2);
      assert.match(err.stderr, /Missing live OVHcloud US Object Storage configuration/);
      return true;
    },
  );

  // 3. Configured R2 without --allow-remote-write refuses to write remotely and redacts account/secrets.
  await assert.rejects(
    () =>
      execFileAsync(process.execPath, [RUN_SCRIPT, '--target', 'r2'], {
        env: {
          PATH: process.env.PATH,
          R2_ACCOUNT_ID: 'accttest123',
          R2_BUCKET: 'backups',
          R2_ACCESS_KEY_ID: 'fake-key',
          R2_SECRET_ACCESS_KEY: 'fake-secret',
        },
      }),
    (err) => {
      assert.equal(err.code, 2);
      assert.match(err.stderr, /Refusing to write to live remote target "r2" \(.*\) without --allow-remote-write/);
      assert.equal(err.stderr.includes('accttest123'), false);
      assert.equal(err.stderr.includes('fake-key'), false);
      assert.equal(err.stderr.includes('fake-secret'), false);
      return true;
    },
  );

  // 4. --dry-run on minio succeeds cleanly with exit code 0.
  const { stdout } = await execFileAsync(process.execPath, [
    RUN_SCRIPT,
    '--target',
    'minio',
    '--scale',
    'smoke',
    '--dry-run',
  ]);
  const parsed = JSON.parse(stdout);
  assert.equal(parsed.mode, 'dry-run');
  assert.equal(parsed.configReady, true);
  assert.equal(parsed.clickhouseImage, DEFAULT_CLICKHOUSE_IMAGE);
});
