import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
import { EventEmitter } from 'node:events';
import http from 'node:http';
import { Readable } from 'node:stream';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

import {
  DEFAULT_CLICKHOUSE_IMAGE,
  DEFAULT_MINIO_IMAGE,
  SCALES,
  assertPinnedMinioImage,
  assertLocalDockerEndpoint,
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
import {
  compareFixture,
  compareSnapshots,
  computeVerdict,
  expectedDeletedRows,
  expectedFixture,
  expectedRollupRows,
  rollupQuery,
  verifyOrderedRollupRows,
  failWithCleanup,
  hashOrderedRows,
  localDocker,
} from './harness.mjs';
import { ensureBucket, listPrefixStats } from './s3-client.mjs';
import { createDockerResources } from './resources.mjs';
import { loopbackHttpRequest } from './loopback-http.mjs';

const execFileAsync = promisify(execFile);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const RUN_SCRIPT = path.join(HERE, 'run.mjs');

test('exact current ClickHouse and MinIO digest and server version pins', () => {
  assert.equal(assertPinnedClickHouseImage(DEFAULT_CLICKHOUSE_IMAGE), DEFAULT_CLICKHOUSE_IMAGE);
  assert.throws(() => assertPinnedClickHouseImage('clickhouse/clickhouse-server:26.3.71.3-alpine'), /exact current pin/);
  assert.throws(() => assertPinnedClickHouseImage(DEFAULT_CLICKHOUSE_IMAGE.split('@')[0]), /exact current pin/);
  assert.throws(() => assertPinnedClickHouseImage(DEFAULT_CLICKHOUSE_IMAGE.replace(/.$/, '8')), /exact current pin/);
  assert.equal(assertPinnedMinioImage(DEFAULT_MINIO_IMAGE), DEFAULT_MINIO_IMAGE);
  assert.throws(() => assertPinnedMinioImage('minio/minio:latest'), /exact current pin/);
  assert.throws(() => assertPinnedClickHouseVersion('26.3.71.3'), /26\.3\.72\.6/);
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

  const r2 = computeVerdict('r2', true, true);
  assert.equal(r2.overallGateStatus, 'PASS');

  const ovh = computeVerdict('ovh', true, true);
  assert.equal(ovh.overallGateStatus, 'PASS_FALLBACK_OVH');
  assert.equal(computeVerdict('r2', true).overallGateStatus, 'PENDING_LIVE_ENDPOINT');
  assert.equal(computeVerdict('s3', true, true).overallGateStatus, 'PENDING_LIVE_ENDPOINT');
  assert.equal(computeVerdict('minio', true, true).overallGateStatus, 'PENDING_LIVE_ENDPOINT');
  assert.equal(computeVerdict('r2', false, true).overallGateStatus, 'FAIL');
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
  ], {});
  assert.equal(parsed.target, 'minio');
  assert.equal(parsed.workload.logsPhase1, 1234);
  assert.equal(parsed.workload.eventsPhase1, 20_000);
  assert.equal(parsed.dryRun, true);

  assert.throws(() => parseCliArgs(['--target', 'gcs']), /Invalid --target/);
  assert.throws(() => parseCliArgs(['--clickhouse-image', 'clickhouse/clickhouse-server:25.3'], {}), /26\.3/);
  assert.throws(() => parseCliArgs(['--minio-image', 'minio/minio:latest'], {}), /exact current pin/);
  assert.throws(() => parseCliArgs(['--scale', '__proto__'], {}), /Invalid --scale/);
  for (const value of ['0', '-1', '3junk', '1.5', '9007199254740992']) {
    assert.throws(() => parseCliArgs(['--logs-phase1', value], {}), /integer/);
  }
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
  ], { env: { PATH: '/nonexistent' } });
  const parsed = JSON.parse(stdout);
  assert.equal(parsed.mode, 'dry-run');
  assert.equal(parsed.configReady, true);
  assert.equal(parsed.clickhouseImage, DEFAULT_CLICKHOUSE_IMAGE);
});


test('MinIO ignores ambient storage configuration and always uses fresh local-only credentials', () => {
  const { config } = resolveTargetConfig({ target: 'minio', runId: 'run-local' }, {
    MINIO_ROOT_USER: 'external-key',
    MINIO_ROOT_PASSWORD: 'external-password',
    MINIO_BUCKET: 'other-bucket',
    MINIO_PREFIX: 'other-prefix',
    MINIO_STRICT_UPLOAD_PART_SIZE: '999',
    R2_ACCESS_KEY_ID: 'fake-ambient-r2',
    R2_SECRET_ACCESS_KEY: 'fake-ambient-secret',
    S3_ENDPOINT: 'https://example.invalid',
  });
  assert.equal(config.endpoint, 'http://bind-backup-minio-run-local:9000');
  assert.equal(config.bucket, 'backups');
  assert.equal(config.prefix, 'backup-gate/run-local');
  assert.equal(config.accessKeyId, 'bindlocalbackup');
  assert.match(config.secretAccessKey, /^local-[a-f0-9]{24}$/);
  assert.equal(config.strictUploadPartSize, 5_242_880);
  const second = resolveTargetConfig({ target: 'minio', runId: 'second' }, {}).config;
  assert.notEqual(config.secretAccessKey, second.secretAccessKey);
});

test('remote prefix override is a parent, not a reusable backup destination', () => {
  const { config } = resolveTargetConfig({ target: 'r2', runId: 'unique-run' }, {
    R2_ACCOUNT_ID: 'dummy',
    R2_BUCKET: 'backups',
    R2_PREFIX: 'test-parent',
    R2_ACCESS_KEY_ID: 'fake-key',
    R2_SECRET_ACCESS_KEY: 'fake-secret',
  });
  assert.equal(config.prefix, 'test-parent/unique-run');
});

test('local Docker socket guard rejects network endpoints and freezes the inspected context', async () => {
  for (const endpoint of ['tcp://127.0.0.1:2375', 'ssh://other', 'https://other', 'unix://relative', 'unix:///a\nssh://other', '']) {
    assert.throws(() => assertLocalDockerEndpoint(endpoint), /local Docker socket/);
  }
  assert.equal(assertLocalDockerEndpoint('unix:///var/run/docker.sock'), 'unix:///var/run/docker.sock');
  assert.equal(assertLocalDockerEndpoint('npipe:////./pipe/docker_engine'), 'npipe:////./pipe/docker_engine');
  const commands = [];
  const fake = async (args, options) => {
    commands.push([args, options.env]);
    if (args[0] === 'context') return { stdout: 'unix:///a/local.sock' };
    return { stdout: 'stub' };
  };
  const docker = await localDocker({ DOCKER_CONTEXT: 'dev', DOCKER_HOST: 'tcp://other', DOCKER_TLS_VERIFY: '1' }, fake);
  await docker(['image', 'inspect', DEFAULT_CLICKHOUSE_IMAGE]);
  assert.deepEqual(commands[0][0], ['context', 'inspect', 'dev', '--format', '{{.Endpoints.docker.Host}}']);
  assert.deepEqual(commands[1][0], ['--host', 'unix:///a/local.sock', 'image', 'inspect', DEFAULT_CLICKHOUSE_IMAGE]);
  assert.equal(commands[1][1].DOCKER_HOST, undefined);
  assert.equal(commands[1][1].DOCKER_CONTEXT, undefined);
  assert.equal(commands[1][1].DOCKER_TLS_VERIFY, undefined);
  await assert.rejects(() => localDocker({ DOCKER_CONTEXT: 'remote' }, async () => ({ stdout: 'ssh://other' })), /local Docker socket/);
});

test('CLI local execution requires explicit intent; remote daemon and existing evidence fail before Docker', async () => {
  // There is no docker executable in this test's PATH; no calls to a daemon
  // or credentials are needed to observe any of these refusals.
  const env = { PATH: '/nonexistent', DOCKER_HOST: 'tcp://example.invalid:2375' };
  await assert.rejects(
    () => execFileAsync(process.execPath, [RUN_SCRIPT, '--target', 'minio'], { env }),
    (err) => err.code === 2 && /without --allow-local-run/.test(err.stderr),
  );
  await assert.rejects(
    () => execFileAsync(process.execPath, [RUN_SCRIPT, '--allow-local-run'], { env }),
    (err) => err.code === 1 && /local Docker socket/.test(err.stderr),
  );
  await assert.rejects(
    () => execFileAsync(process.execPath, [RUN_SCRIPT, '--allow-local-run', '--write-report', path.join(HERE, 'README.md')], { env }),
    (err) => err.code === 1 && /Refusing to overwrite existing evidence/.test(err.stderr),
  );
});

test('independent oracle matches historical standard fixture and deletion boundary cases', () => {
  const phase1 = expectedFixture(SCALES.standard, 1);
  assert.equal(phase1.logs, 100_000);
  assert.equal(phase1.events, 100_000);
  assert.equal(phase1.deletePredicateCount, 869);
  const phase2 = expectedFixture(SCALES.standard, 2);
  assert.deepEqual(phase2, {
    logs: 125_000, events: 123_914, deleted: 1086, deletePredicateCount: 0,
    eventsBeforeDelete: 125_000, alpha: 10_000, beta: 2500,
    bodyBytes: '37172500', distinctActors: 500,
  });
  for (const count of [0, 1, 92, 93, 207, 208, 1234, 25_000]) {
    const want = Array.from({ length: count }, (_, n) => n)
      .filter((n) => n % 5 === 2 && n % 23 === 0).length;
    assert.equal(expectedDeletedRows(count), want);
  }
});

test('ordered payload digest counts escaped TSV rows without buffering and rejects a truncated row', async () => {
  const tsv = Buffer.from('1\talpha\\nxxx\n2\tbeta\n');
  const a = await hashOrderedRows([tsv]);
  const b = await hashOrderedRows([tsv.subarray(0, 3), tsv.subarray(3, 9), tsv.subarray(9)]);
  assert.deepEqual(a, b);
  assert.equal(a.rows, 2);
  assert.equal(a.bytes, tsv.length);
  assert.equal(a.sha256, crypto.createHash('sha256').update(tsv).digest('hex'));
  const changed = await hashOrderedRows([Buffer.from('1\talpha\\nxxx\n2\tzeta\n')]);
  assert.equal(changed.rows, a.rows);
  assert.equal(changed.bytes, a.bytes);
  assert.notEqual(changed.sha256, a.sha256);
  await assert.rejects(() => hashOrderedRows([tsv.subarray(0, -1)]), /Incomplete/);
});

// Synthetic result objects, not database receipts: exercise each rejection
// independently, including a source and restore that agree on a wrong count.
function snapshotForTest(workload, phase) {
  const expected = expectedFixture(workload, phase);
  const payload = (count) => ({ rows: count, bytes: count * 10, sha256: 'a'.repeat(64) });
  const table = (count) => ({
    row_count: String(count), distinct_rec_seq: String(count), invalid_identity_count: '0',
    min_rec_seq: '1', max_rec_seq: String(count),
    content_hash: '123', by_project: [], payload: payload(count),
  });
  return {
    tables: [
      { name: 'event_counts_1m', engine: 'AggregatingMergeTree' },
      { name: 'events', engine: 'MergeTree' },
      { name: 'logs', engine: 'MergeTree' },
      { name: 'template_counts_1m', engine: 'SummingMergeTree' },
      { name: 'template_counts_1m_mv', engine: 'MaterializedView' },
    ],
    logs: {
      ...table(expected.logs), total_body_bytes: expected.bodyBytes, payload_mismatch_count: '0',
      alpha_token_hits: String(expected.alpha), beta_token_hits: String(expected.beta),
    },
    events: {
      ...table(expected.events), delete_predicate_count: String(expected.deletePredicateCount),
      sum_i01: '5', sum_f01: 2, count_b01_true: '3', count_t01_non_null: '5',
    },
    template_counts_1m: {
      total_record_count: String(expected.logs), total_body_bytes: expected.bodyBytes, by_project: [],
      buckets: payload(expected.logs), expected_buckets: payload(expected.logs),
    },
    event_counts_1m: {
      total_event_count: String(expected.eventsBeforeDelete), distinct_actors: String(expected.distinctActors), by_project: [],
      buckets: payload(expected.eventsBeforeDelete), expected_buckets: payload(expected.eventsBeforeDelete),
    },
  };
}

test('fixture oracle rejects identical but wrong source/restored counts and delete membership', () => {
  const baseline = snapshotForTest(SCALES.standard, 2);
  assert.equal(compareFixture(baseline, SCALES.standard, 2, 'baseline').ok, true);
  const wrong = structuredClone(baseline);
  wrong.events.row_count = '123913';
  assert.equal(compareSnapshots(wrong, wrong, 'same').ok, true);
  assert.match(compareFixture(wrong, SCALES.standard, 2, 'wrong').diffs.join(' '), /events.row_count/);
  wrong.events.row_count = baseline.events.row_count;
  wrong.events.invalid_identity_count = '1';
  wrong.events.delete_predicate_count = '1';
  assert.match(compareFixture(wrong, SCALES.standard, 2, 'deleted').diffs.join(' '), /delete_predicate_count/);
  assert.match(compareFixture(wrong, SCALES.standard, 2, 'deleted').diffs.join(' '), /invalid_identity_count/);
});

test('same-count duplicates, content tampering, missing stream evidence and double-counted rollups fail', () => {
  const baseline = snapshotForTest(SCALES.standard, 1);
  assert.equal(compareSnapshots(baseline, structuredClone(baseline), 'restore').ok, true);
  const corrupt = (edit, fixturePattern, comparePattern) => {
    const restored = structuredClone(baseline);
    edit(restored);
    assert.equal(restored.logs.row_count, baseline.logs.row_count);
    assert.equal(restored.events.row_count, baseline.events.row_count);
    if (fixturePattern) assert.match(compareFixture(restored, SCALES.standard, 1, 'fixture').diffs.join(' '), fixturePattern);
    assert.match(compareSnapshots(baseline, restored, 'restore').diffs.join(' '), comparePattern);
  };
  corrupt((s) => { s.logs.distinct_rec_seq = '99999'; }, /distinct_rec_seq/, /distinct_rec_seq/);
  corrupt((s) => { s.events.distinct_rec_seq = '99999'; }, /distinct_rec_seq/, /distinct_rec_seq/);
  corrupt((s) => { s.logs.payload_mismatch_count = '1'; }, /payload_mismatch_count/, /payload_mismatch_count/);
  corrupt((s) => { s.events.payload.sha256 = 'b'.repeat(64); }, null, /events.payload/);
  corrupt((s) => { s.logs.payload.rows--; }, /payload.rows/, /logs.payload/);
  corrupt((s) => { s.template_counts_1m.total_record_count = '200000'; }, /total_record_count/, /total_record_count/);
});

test('rollup comparison rejects a wholesale minute-key shift with unchanged totals', async () => {
  const source = snapshotForTest(SCALES.standard, 1);
  const anchor = 1700000039;
  const tables = ['template_counts_1m', 'event_counts_1m'];
  for (const table of tables) {
    source[table].buckets = await hashOrderedRows(expectedRollupRows(table, SCALES.standard, 1, anchor));
    source[table].expected_buckets = source[table].buckets;
    assert.equal(source[table].buckets.rows, 100_000);
  }
  assert.equal(compareFixture(source, SCALES.standard, 1, 'source').ok, true);
  assert.equal(compareSnapshots(source, structuredClone(source), 'correct').ok, true);
  for (const table of tables) {
    const restored = structuredClone(source);
    // Move every minute into a disjoint interval without changing any
    // global/project aggregate, key dimensions other than minute, or values.
    const shifted = function* () {
      for (const chunk of expectedRollupRows(table, SCALES.standard, 1, anchor)) {
        yield chunk.replace(/^([0-9]+)\t/gm, (_, minute) => `${Number(minute) + 6_000_000}\t`);
      }
    };
    restored[table].buckets = await hashOrderedRows(shifted());
    assert.equal(source[table].buckets.rows, restored[table].buckets.rows);
    assert.equal(source[table].buckets.bytes, restored[table].buckets.bytes);
    assert.match(compareSnapshots(source, restored, 'shifted').diffs.join(' '), new RegExp(table + '\\.buckets'));
    assert.equal(compareSnapshots(restored, restored, 'same_wrong').ok, true);
    assert.match(compareFixture(restored, SCALES.standard, 1, 'same_wrong').diffs.join(' '), new RegExp(table + '\\.buckets'));
    await assert.rejects(
      () => verifyOrderedRollupRows(shifted(), expectedRollupRows(table, SCALES.standard, 1, anchor), table),
      /logical bucket key or merged value mismatch/,
    );
    delete restored[table].buckets;
    assert.match(compareFixture(restored, SCALES.standard, 1, 'missing').diffs.join(' '), /invalid logical bucket evidence/);
  }
});

test('logical rollup SQL groups every key and merges values rather than physical part rows', () => {
  for (const [table, key, values] of [
    ['template_counts_1m', 'project_id, env, service, template_id, event_id, severity', 'sum(record_count), sum(body_bytes)'],
    ['event_counts_1m', 'project_id, event_id, env', 'sumMerge(event_count), uniqMerge(distinct_actors)'],
  ]) {
    const sql = rollupQuery('fixture', table);
    assert.match(sql, /SELECT toUnixTimestamp\(minute\) AS minute_epoch/);
    assert.ok(sql.includes(`GROUP BY minute, ${key}`));
    assert.ok(sql.includes(`ORDER BY minute_epoch, ${key}`));
    assert.ok(sql.includes(`${key}, ${values}`));
  }
});

test('independent logical bucket oracle handles unaligned minutes, phase offsets and alpha/beta body bytes', async () => {
  const workload = { logsPhase1: 3, logsPhase2: 2, eventsPhase1: 3, eventsPhase2: 2, payloadBytes: 10 };
  const anchor = 1700000039; // first input is one second before a minute boundary
  const expected = {
    template_counts_1m: [
      '1699999980\t1\tprod\tgateway\t1000\t2000\t9\t1\t73',
      '1700000040\t2\tstaging\tapi\t1001\t2001\t2\t1\t49',
      '1700000040\t3\tdev\tloader\t1002\t2002\t3\t1\t49',
      '1700172780\t1\tprod\tgateway\t1000\t2000\t9\t1\t72',
      '1700172840\t2\tstaging\tapi\t1001\t2001\t2\t1\t49',
    ],
    event_counts_1m: [
      '1699999980\t1\t2000\tprod\t1\t1',
      '1700000040\t2\t2001\tstaging\t1\t1',
      '1700000040\t3\t2002\tdev\t1\t1',
      '1700172780\t1\t2000\tprod\t1\t1',
      '1700172840\t2\t2001\tstaging\t1\t1',
    ],
  };
  for (const [table, lines] of Object.entries(expected)) {
    for (const phase of [1, 2]) {
      const want = Buffer.from(lines.slice(0, phase === 1 ? 3 : 5).join('\n') + '\n');
      const evidence = await verifyOrderedRollupRows(
        [want.subarray(0, 11), want.subarray(11, 87), want.subarray(87)],
        expectedRollupRows(table, workload, phase, anchor), table,
      );
      assert.deepEqual(evidence.buckets, await hashOrderedRows([want]));
      assert.deepEqual(evidence.expected_buckets, evidence.buckets);
    }
  }
});

test('rollup oracle merges repeated cycles and overlapping phases without subtracting pre-delete event inputs', () => {
  const anchor = 1700000040;
  const workload = { logsPhase1: 172802, logsPhase2: 2, eventsPhase1: 604801, eventsPhase2: 94, payloadBytes: 10 };
  // n=1 and n=172801 share all template keys, including severity. The
  // event time cycle repeats n=0 and n=604800; actor 0 and 300 are distinct.
  const firstTemplateMinute = expectedRollupRows('template_counts_1m', workload, 2, anchor).next().value;
  assert.ok(firstTemplateMinute.includes('1700000040\t2\tstaging\tapi\t1001\t2001\t2\t2\t98\n'));
  const firstEventMinute = expectedRollupRows('event_counts_1m', workload, 2, anchor).next().value;
  assert.ok(firstEventMinute.includes('1700000040\t1\t2000\tprod\t2\t2\n'));
  // Phase 1 n=172800 overlaps phase 2 n=0. No count or actor state is
  // lost on phase union. n=92 in phase 2 is still in the pre-delete rollup.
  let overlap = false, deleted = false, eventTotals = 0;
  for (const rows of expectedRollupRows('event_counts_1m', workload, 2, anchor)) {
    overlap ||= rows.includes('1700172840\t1\t2000\tprod\t2\t2\n');
    deleted ||= rows.includes('1700172900\t3\t2004\tdev\t2\t2\n');
    for (const row of rows.trimEnd().split('\n')) eventTotals += Number(row.split('\t')[4]);
  }
  assert.equal(overlap, true);
  assert.equal(deleted, true);
  assert.equal(eventTotals, workload.eventsPhase1 + workload.eventsPhase2);
  // More than five cycles repeat an actor within the same logical bucket.
  // The merged uniq value must be 5, not the sum of seven partial counts.
  const repeatedActors = expectedRollupRows('event_counts_1m', SCALES['multi-gb'], 2, anchor).next().value;
  assert.ok(repeatedActors.includes('1700000040\t1\t2000\tprod\t7\t5\n'));
});

test('multi-GB rollup oracle accounts for every pre-delete event and log byte without materializing all buckets', () => {
  const workload = SCALES['multi-gb'];
  const expected = expectedFixture(workload, 2);
  const totals = {};
  for (const table of ['template_counts_1m', 'event_counts_1m']) {
    let count = 0, value = 0, buckets = 0;
    for (const chunk of expectedRollupRows(table, workload, 2, 1700000039)) {
      for (const row of chunk.trimEnd().split('\n')) {
        const fields = row.split('\t');
        count += Number(fields.at(-2));
        value += Number(fields.at(-1));
        buckets++;
      }
    }
    totals[table] = { count, value, buckets };
  }
  assert.equal(totals.template_counts_1m.count, expected.logs);
  assert.equal(totals.template_counts_1m.value, Number(expected.bodyBytes));
  assert.ok(totals.template_counts_1m.buckets < expected.logs);
  assert.equal(totals.event_counts_1m.count, expected.eventsBeforeDelete);
  assert.ok(totals.event_counts_1m.buckets < expected.eventsBeforeDelete);
});


test('exact rollup stream rejects changed keys, redistributed values, duplicate/missing and truncated rows', async () => {
  for (const [table, rows] of [
    ['template_counts_1m', ['1700000040\t1\tprod\tgateway\t1000\t2000\t1\t2\t80\n', '1700000100\t1\tprod\tgateway\t1000\t2000\t1\t3\t90\n']],
    ['event_counts_1m', ['1700000040\t1\t2000\tprod\t2\t1\n', '1700000100\t1\t2000\tprod\t3\t2\n']],
  ]) {
    const good = rows.join('');
    const keys = table === 'template_counts_1m'
      ? ['1700000040', '1', 'prod', 'gateway', '1000', '2000', '1']
      : ['1700000040', '1', '2000', 'prod'];
    const replacement = table === 'template_counts_1m'
      ? ['1700000160', '2', 'staging', 'loader', '1001', '2001', '9']
      : ['1700000160', '2', '2001', 'staging'];
    const first = rows[0].trimEnd().split('\t');
    for (let field = 0; field < keys.length; field++) {
      assert.equal(first[field], keys[field]);
      const altered = [...first];
      altered[field] = replacement[field];
      await assert.rejects(() => verifyOrderedRollupRows([altered.join('\t') + '\n' + rows[1]], rows, table), /mismatch/);
    }
    const second = rows[1].trimEnd().split('\t');
    for (let field = keys.length; field < first.length; field++) {
      const a = [...first], b = [...second];
      [a[field], b[field]] = [b[field], a[field]]; // keep total of this value unchanged
      await assert.rejects(() => verifyOrderedRollupRows([a.join('\t') + '\n' + b.join('\t') + '\n'], rows, table), /mismatch/);
    }
    for (const invalid of [rows[0], good + rows[1], rows[0] + rows[0], good.slice(0, -1), good + 'HTTP error']) {
      await assert.rejects(() => verifyOrderedRollupRows([invalid], rows, table), /logical bucket/);
    }
    assert.deepEqual((await verifyOrderedRollupRows([good], rows, table)).buckets, await hashOrderedRows(rows));
  }
});

test('S3 evidence pagination is complete or fails closed (mocked fetch only)', async (t) => {
  const config = {
    endpoint: 'https://example.invalid', region: 'us-east-1', bucket: 'dummy',
    prefix: 'run/', accessKeyId: 'dummy-key', secretAccessKey: 'dummy-secret',
  };
  const page = (sizes, truncated, token = '') =>
    '<ListBucketResult>' + sizes.map((size) => `<Contents><Size>${size}</Size></Contents>`).join('') +
    `<IsTruncated>${truncated}</IsTruncated>` +
    (token ? `<NextContinuationToken>${token}</NextContinuationToken>` : '') + '</ListBucketResult>';
  const pages = [page([5, 7], true, 'a&amp;b'), page([11], false)];
  const urls = [];
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    urls.push(String(url));
    assert.equal(options.redirect, 'error');
    assert.equal(url.hostname, 'example.invalid');
    return new Response(pages.shift(), { status: 200 });
  });
  assert.deepEqual(await listPrefixStats(config), { objectCount: 3, totalBytes: 23, maxObjectBytes: 11 });
  assert.equal(new URL(urls[1]).searchParams.get('continuation-token'), 'a&b');
  pages.push(page([1], true));
  await assert.rejects(() => listPrefixStats(config), /missing continuation token/);
  pages.push(page([1], true, 'same'), page([1], true, 'same'));
  await assert.rejects(() => listPrefixStats(config), /Repeated S3 listing/);
  pages.push('<ListBucketResult/>');
  await assert.rejects(() => listPrefixStats(config), /missing IsTruncated/);
  pages.push('<ListBucketResult><Contents></Contents><IsTruncated>false</IsTruncated></ListBucketResult>');
  await assert.rejects(() => listPrefixStats(config), /missing Size/);
});

test('new disposable bucket creation may not mistake a conflict for success (mocked fetch only)', async (t) => {
  t.mock.method(globalThis, 'fetch', async () => new Response('BucketAlreadyExists', { status: 409 }));
  await assert.rejects(() => ensureBucket({
    endpoint: 'http://example.invalid', region: 'us-east-1', bucket: 'dummy',
    accessKeyId: 'dummy-key', secretAccessKey: 'dummy-secret',
  }), /HTTP 409/);
});

// A synthetic Docker state machine; none of these controls invokes the CLI,
// contacts a daemon, allocates a resource, or performs any real deletion.
function mockResourceDocker() {
  const commands = [];
  const objects = new Map();
  const faults = {};
  let sequence = 0;
  const invoke = async (args) => {
    commands.push(args);
    const [kind, verb] = args;
    const id = args.at(-1);
    if (verb === 'create') {
      const name = kind === 'network' ? args.at(-1) : args[args.indexOf('--name') + 1];
      if (faults.createName === name) throw new Error('Synthetic name already in use');
      const labels = {};
      args.forEach((arg, i) => {
        if (arg !== '--label') return;
        const value = args[i + 1];
        const at = value.indexOf('=');
        labels[value.slice(0, at)] = value.slice(at + 1);
      });
      const assignedId = (++sequence).toString(16).padStart(64, '0');
      objects.set(assignedId, { kind, name, id: assignedId, labels, imageId: kind === 'container' ? args.at(-1) : null });
      if (faults.afterCreate) await faults.afterCreate(kind);
      return { ok: true, stdout: faults.invalidId ? 'unconfirmed ID' : assignedId };
    }
    const object = objects.get(id);
    assert.ok(object, 'operations must use an ID returned by a successful create');
    assert.equal(object.kind, kind);
    if (verb === 'inspect') {
      if (faults.inspectId === id) throw new Error('Synthetic inspection unavailable');
      const result = [object.id, object.labels['bind.gate'], object.labels['bind.run_id'], object.labels['bind.run_owner']];
      if (kind === 'container') result.push(object.imageId);
      return { ok: true, stdout: JSON.stringify(result) };
    }
    if (verb === 'start') {
      if (faults.start) throw new Error('Synthetic start failure');
      return { ok: true, stdout: id };
    }
    if (verb === 'rm') {
      if (faults.removeId === id) throw new Error('Synthetic removal not found');
      objects.delete(id);
      return { ok: true, stdout: id };
    }
    assert.fail('Unexpected mock Docker command: ' + args.join(' '));
  };
  return { invoke, commands, objects, faults };
}

const fakeImageId = 'sha256:' + 'd'.repeat(64);
const noLog = () => {};
const removals = (mock) => mock.commands.filter((args) => args[1] === 'rm');

test('resource ledger witnesses successful creates and removes only inspected full IDs', async () => {
  const mock = mockResourceDocker();
  const logs = [];
  const resources = createDockerResources(mock.invoke, 'same-run', (line) => logs.push(line));
  assert.deepEqual(resources.evidence(), { networkEvidence: undefined, containerEvidence: {} });
  const networkId = await resources.createNetwork('synthetic-network');
  const sourceId = await resources.createContainer('synthetic-source', networkId, fakeImageId, [fakeImageId]);
  const { networkEvidence, containerEvidence } = resources.evidence();
  const witness = containerEvidence['synthetic-source'];
  assert.equal(networkEvidence.networkId, networkId);
  assert.equal(witness.containerId, sourceId);
  assert.equal(witness.imageId, fakeImageId);
  assert.equal(witness.labels['bind.run_id'], 'same-run');
  assert.match(witness.labels['bind.run_owner'], /^[0-9a-f-]{36}$/);
  assert.deepEqual(witness.labels, networkEvidence.labels);
  const createArgs = mock.commands.find((args) => args[0] === 'container' && args[1] === 'create');
  assert.equal(createArgs[createArgs.indexOf('--network') + 1], networkId);
  assert.ok(logs.some((line) => line.includes(networkId) && line.includes(witness.labels['bind.run_owner'])));
  await resources.removeContainer(sourceId);
  await resources.close();
  await resources.close();
  assert.deepEqual(removals(mock), [
    ['container', 'rm', '-f', '-v', sourceId],
    ['network', 'rm', networkId],
  ]);
  for (const removal of removals(mock)) {
    const prior = mock.commands[mock.commands.indexOf(removal) - 1];
    assert.deepEqual([prior[0], prior[1], prior.at(-1)], [removal[0], 'inspect', removal.at(-1)]);
  }
  assert.equal(mock.objects.size, 0);
  const anotherMock = mockResourceDocker();
  const another = createDockerResources(anotherMock.invoke, 'same-run', noLog);
  await another.createNetwork('synthetic-network');
  assert.notEqual(another.evidence().networkEvidence.labels['bind.run_owner'], witness.labels['bind.run_owner']);
  await another.close();
});

test('unsuccessful network creation records no ID and never cleans up by name', async () => {
  const mock = mockResourceDocker();
  const logs = [];
  const resources = createDockerResources(mock.invoke, 'run', (line) => logs.push(line));
  mock.faults.createName = 'already-used-network';
  await assert.rejects(() => resources.createNetwork('already-used-network'), /name already in use/);
  await assert.rejects(() => resources.close(), /Unconfirmed creation.*no new ID recorded/);
  assert.equal(resources.evidence().networkEvidence, undefined);
  assert.equal(mock.commands.length, 1);
  assert.ok(logs.some((line) => /already-used-network.*run owner.*no name-based cleanup/.test(line)));
});

test('unsuccessful container creation never records the colliding name or removes its resource', async () => {
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  const networkId = await resources.createNetwork('synthetic-network');
  const owned = await resources.createContainer('owned-container', networkId, fakeImageId, [fakeImageId]);
  mock.faults.createName = 'already-used-container';
  await assert.rejects(() => resources.createContainer('already-used-container', networkId, fakeImageId, [fakeImageId]), /name already in use/);
  assert.deepEqual(Object.keys(resources.evidence().containerEvidence), ['owned-container']);
  await assert.rejects(() => resources.close(), /Unconfirmed creation of container already-used-container/);
  assert.deepEqual(removals(mock), [
    ['container', 'rm', '-f', '-v', owned],
    ['network', 'rm', networkId],
  ]);
});

test('successful create with unconfirmed ID fails closed without a name lookup', async () => {
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  mock.faults.invalidId = true;
  await assert.rejects(() => resources.createNetwork('synthetic-network'), /Missing or non-unique full ID/);
  await assert.rejects(() => resources.close(), /Unconfirmed creation/);
  assert.equal(resources.evidence().networkEvidence, undefined);
  assert.equal(mock.commands.length, 1);
});

test('start failure keeps the successful container create ID available for verified cleanup', async () => {
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  const networkId = await resources.createNetwork('synthetic-network');
  mock.faults.start = true;
  await assert.rejects(() => resources.createContainer('synthetic-container', networkId, fakeImageId, [fakeImageId]), /start failure/);
  const containerId = resources.evidence().containerEvidence['synthetic-container'].containerId;
  await resources.close();
  assert.deepEqual(removals(mock), [
    ['container', 'rm', '-f', '-v', containerId],
    ['network', 'rm', networkId],
  ]);
});

test('uncertain ownership or inspection refuses cleanup of that resource and retains its witness', async () => {
  const changes = [
    (record) => { record.id = '9'.repeat(64); },
    (record) => { record.labels['bind.gate'] = 'other'; },
    (record) => { record.labels['bind.run_id'] = 'other-run'; },
    (record) => { delete record.labels['bind.run_owner']; },
    (record) => { record.imageId = 'sha256:' + 'e'.repeat(64); },
    (_record, mock, id) => { mock.faults.inspectId = id; },
  ];
  for (const change of changes) {
    const mock = mockResourceDocker();
    const resources = createDockerResources(mock.invoke, 'run', noLog);
    const networkId = await resources.createNetwork('synthetic-network');
    const id = await resources.createContainer('synthetic-container', networkId, fakeImageId, [fakeImageId]);
    change(mock.objects.get(id), mock, id);
    await assert.rejects(() => resources.close(), /Unconfirmed removal of container synthetic-container/);
    assert.ok(mock.objects.has(id));
    assert.ok(!removals(mock).some((args) => args.at(-1) === id));
    assert.equal(resources.evidence().containerEvidence['synthetic-container'].containerId, id);
  }
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  const networkId = await resources.createNetwork('synthetic-network');
  delete mock.objects.get(networkId).labels['bind.run_owner'];
  await assert.rejects(() => resources.close(), /Cannot verify ownership of network/);
  assert.deepEqual(removals(mock), []);
  assert.equal(resources.evidence().networkEvidence.networkId, networkId);
});

test('initial unconfirmed ownership prevents start and reinspection must prove ownership before removal', async () => {
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  const networkId = await resources.createNetwork('synthetic-network');
  mock.faults.afterCreate = (kind) => {
    if (kind === 'container') {
      const [id] = [...mock.objects.keys()].slice(-1);
      delete mock.objects.get(id).labels['bind.run_owner'];
    }
  };
  await assert.rejects(() => resources.createContainer('synthetic-container', networkId, fakeImageId, [fakeImageId]), /Cannot verify ownership/);
  const id = resources.evidence().containerEvidence['synthetic-container'].containerId;
  assert.ok(!mock.commands.some((args) => args[1] === 'start'));
  await assert.rejects(() => resources.close(), /Cannot verify ownership/);
  assert.ok(!removals(mock).some((args) => args.at(-1) === id));
});

test('failed gate preserves and redacts the original failure as well as cleanup diagnostics', async () => {
  const logs = [];
  const gateError = new Error('synthetic gate error: dummy-key');
  const cleanupError = new Error('synthetic cleanup error: dummy-secret');
  const secrets = ['dummy-key', 'dummy-secret'];
  const log = (message) => logs.push(message);
  await assert.rejects(
    () => failWithCleanup(gateError, async () => { throw cleanupError; }, secrets, log),
    (err) => {
      assert.equal(err.message, 'synthetic gate error: <REDACTED>\nCleanup failed: synthetic cleanup error: <REDACTED>');
      return true;
    },
  );
  assert.deepEqual(logs, ['[backup-gate] Failure: synthetic gate error: <REDACTED>']);
  await assert.rejects(() => failWithCleanup(cleanupError, async () => { throw cleanupError; }, secrets, noLog),
    (err) => err.message === 'synthetic cleanup error: <REDACTED>');
  await assert.rejects(() => failWithCleanup(gateError, async () => {}, secrets, noLog),
    (err) => err.message === 'synthetic gate error: <REDACTED>');
});

test('unconfirmed early removal is retained as a failure even if later cleanup runs', async () => {
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  const networkId = await resources.createNetwork('synthetic-network');
  const containerId = await resources.createContainer('synthetic-container', networkId, fakeImageId, [fakeImageId]);
  mock.faults.removeId = containerId;
  await assert.rejects(() => resources.removeContainer(containerId), /Unconfirmed removal.*not found/);
  delete mock.faults.removeId;
  await assert.rejects(() => resources.close(), /Unconfirmed removal.*not found/);
  assert.equal(removals(mock).filter((args) => args.at(-1) === containerId).length, 1);
  assert.ok(mock.objects.has(containerId));
});

test('cleanup waits for an in-flight create response and will not start another container', async () => {
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  const networkId = await resources.createNetwork('synthetic-network');
  let finishCreate;
  let creating;
  const createStarted = new Promise((resolve) => { creating = resolve; });
  mock.faults.afterCreate = () => {
    creating();
    return new Promise((resolve) => { finishCreate = resolve; });
  };
  const createResult = resources.createContainer('synthetic-container', networkId, fakeImageId, [fakeImageId]);
  const interrupted = assert.rejects(createResult, /Interrupted after container creation/);
  await createStarted;
  const cleanup = resources.close();
  assert.deepEqual(removals(mock), []);
  assert.throws(() => resources.createNetwork('another-network'), /cleanup has begun/);
  finishCreate();
  await interrupted;
  await cleanup;
  const containerId = resources.evidence().containerEvidence['synthetic-container'].containerId;
  assert.deepEqual(removals(mock), [
    ['container', 'rm', '-f', '-v', containerId],
    ['network', 'rm', networkId],
  ]);
  assert.equal(mock.commands.filter((args) => args[1] === 'start').length, 0);
});

test('explicit keep-on-fail retains recorded IDs without requesting removal', async () => {
  const mock = mockResourceDocker();
  const resources = createDockerResources(mock.invoke, 'run', noLog);
  const networkId = await resources.createNetwork('synthetic-network');
  const id = await resources.createContainer('synthetic-container', networkId, fakeImageId, [fakeImageId]);
  await resources.close({ retain: true });
  assert.deepEqual(removals(mock), []);
  assert.equal(resources.evidence().containerEvidence['synthetic-container'].containerId, id);
});

test('local loopback HTTP and signed MinIO requests use an explicit direct agent with synthetic proxy settings', async (t) => {
  // All HTTP operations, including fetch, are stubbed. No sockets, DNS or
  // endpoints (including loopback) are contacted.
  const proxySettings = {
    HTTP_PROXY: 'http://proxy.invalid:1234',
    HTTPS_PROXY: 'http://proxy.invalid:1234',
    ALL_PROXY: 'http://proxy.invalid:1234',
    http_proxy: 'http://proxy.invalid:1234',
    https_proxy: 'http://proxy.invalid:1234',
    all_proxy: 'http://proxy.invalid:1234',
    NO_PROXY: '',
    no_proxy: '',
    NODE_USE_ENV_PROXY: '1',
  };
  const originalEnv = Object.fromEntries(Object.keys(proxySettings).map((key) => [key, process.env[key]]));
  Object.assign(process.env, proxySettings);
  t.after(() => {
    for (const [key, value] of Object.entries(originalEnv)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
  t.mock.method(globalThis, 'fetch', async () => assert.fail('Local HTTP must not use global fetch'));
  const calls = [];
  const pages = [
    [200, 'Ok.\n'],
    [200, '1\talpha\n2\tbeta\n'],
    [200, ''],
    [200, '<ListBucketResult><Contents><Size>4</Size></Contents><IsTruncated>false</IsTruncated></ListBucketResult>'],
    [302, 'redirect'],
  ];
  t.mock.method(http, 'request', (url, options, respond) => {
    assert.equal(url.hostname, '127.0.0.1');
    assert.equal(url.protocol, 'http:');
    assert.ok(options.agent instanceof http.Agent);
    assert.notEqual(options.agent, http.globalAgent);
    assert.deepEqual(options.agent.options.proxyEnv, {});
    const request = new EventEmitter();
    request.end = (body) => {
      calls.push({ url, options, body });
      const [status, content] = pages.shift();
      const response = Readable.from([Buffer.from(content)]);
      response.statusCode = status;
      response.headers = status === 302 ? { location: 'http://example.invalid' } : {};
      respond(response);
    };
    return request;
  });
  const base = 'http://127.0.0.1:12345';
  assert.equal(await (await loopbackHttpRequest(base + '/ping')).text(), 'Ok.\n');
  const query = await loopbackHttpRequest(base, { method: 'POST', body: 'SELECT synthetic' });
  const digest = await hashOrderedRows(query.body);
  assert.equal(digest.rows, 2);
  assert.equal(calls[1].options.headers['Content-Length'], Buffer.byteLength('SELECT synthetic'));
  assert.equal(calls[1].body, 'SELECT synthetic');
  const config = {
    localOnly: true, endpoint: base, region: 'us-east-1', bucket: 'dummy',
    prefix: 'synthetic/', accessKeyId: 'dummy-key', secretAccessKey: 'dummy-secret',
  };
  assert.deepEqual(await ensureBucket(config), { created: true, status: 200 });
  assert.deepEqual(await listPrefixStats(config), { objectCount: 1, totalBytes: 4, maxObjectBytes: 4 });
  assert.equal(calls[2].options.method, 'PUT');
  assert.equal(calls[3].options.method, 'GET');
  for (const call of calls.slice(2, 4)) {
    assert.match(call.options.headers.Authorization, /^AWS4-HMAC-SHA256 Credential=dummy-key\//);
  }
  await assert.rejects(() => loopbackHttpRequest(base + '/ping'), /Unexpected redirect/);
  await assert.rejects(() => ensureBucket({ ...config, endpoint: 'http://example.invalid' }), /require an explicit IPv4 loopback/);
  assert.equal(calls.length, 5);
  for (const [key, value] of Object.entries(proxySettings)) assert.equal(process.env[key], value);
});
