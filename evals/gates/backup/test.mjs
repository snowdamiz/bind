import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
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
  hashOrderedRows,
  localDocker,
} from './harness.mjs';
import { ensureBucket, listPrefixStats } from './s3-client.mjs';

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
    },
    event_counts_1m: {
      total_event_count: String(expected.eventsBeforeDelete), distinct_actors: String(expected.distinctActors), by_project: [],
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
