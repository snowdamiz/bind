import { execFile } from 'node:child_process';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

import {
  PINNED_CLICKHOUSE_LINE,
  assertPinnedClickHouseVersion,
  redactSecrets,
  renderBackupSql,
  renderClickHouseServerConfigXml,
  renderClickHouseUsersConfigXml,
} from './config.mjs';
import { ensureBucket, listPrefixStats } from './s3-client.mjs';

const execFileAsync = promisify(execFile);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCHEMA_SQL_PATH = path.join(HERE, 'schema.sql');

async function docker(args, { allowFail = false } = {}) {
  try {
    const { stdout, stderr } = await execFileAsync('docker', args, {
      maxBuffer: 16 * 1024 * 1024,
    });
    return { ok: true, stdout: stdout.trim(), stderr: stderr.trim() };
  } catch (err) {
    if (allowFail) {
      return {
        ok: false,
        stdout: String(err.stdout ?? '').trim(),
        stderr: String(err.stderr ?? '').trim(),
        code: err.code,
      };
    }
    const detail = [err.stderr, err.stdout, err.message].filter(Boolean).join('\n');
    throw new Error(`docker ${args.join(' ')} failed:\n${detail}`);
  }
}

async function getPublishedPort(containerName, containerPort) {
  const { stdout } = await docker(['port', containerName, String(containerPort)]);
  const firstLine = stdout.split(/\r?\n/)[0]?.trim() || '';
  const match = /:(\d+)$/.exec(firstLine);
  if (!match) {
    throw new Error(`Could not determine published port for ${containerName}:${containerPort} (got "${stdout}")`);
  }
  return Number.parseInt(match[1], 10);
}

async function waitForHttpOk(url, { timeoutMs = 60_000, intervalMs = 500, label = url } = {}) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(url);
      if (res.ok) return;
      lastErr = `HTTP ${res.status}`;
    } catch (err) {
      lastErr = err.message;
    }
    await new Promise((r) => setTimeout(r, intervalMs));
  }
  throw new Error(`Timed out waiting for ${label} after ${timeoutMs}ms (last error: ${lastErr})`);
}

async function chQuery(baseUrl, sql, { format = null, params = {} } = {}) {
  const url = new URL(baseUrl);
  if (format) {
    url.searchParams.set('default_format', format);
  }
  for (const [k, v] of Object.entries(params)) {
    url.searchParams.set(k, String(v));
  }
  const res = await fetch(url, {
    method: 'POST',
    body: sql,
  });
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`ClickHouse query failed (HTTP ${res.status}):\nSQL: ${sql}\nResponse: ${text}`);
  }
  if (format === 'JSONEachRow') {
    const lines = text
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter(Boolean);
    return lines.map((line) => JSON.parse(line));
  }
  if (format === 'JSON') {
    return JSON.parse(text);
  }
  return text.trim();
}

function extractS3ProfileSummary(profileEvents) {
  const pe = profileEvents && typeof profileEvents === 'object' ? profileEvents : {};
  const num = (k) => Number(pe[k] || 0);
  return {
    s3WriteRequests: num('S3WriteRequestsCount'),
    s3ReadRequests: num('S3ReadRequestsCount'),
    s3PutObject: num('S3PutObject'),
    s3GetObject: num('S3GetObject'),
    s3HeadObject: num('S3HeadObject'),
    s3ListObjects: num('S3ListObjects'),
    s3CreateMultipartUpload: num('S3CreateMultipartUpload'),
    s3UploadPart: num('S3UploadPart'),
    s3CompleteMultipartUpload: num('S3CompleteMultipartUpload'),
  };
}

async function runAsyncBackupOrRestore(baseUrl, sql, expectedFinalStatus, { timeoutMs = 1_800_000 } = {}) {
  const startedAt = Date.now();
  const rows = await chQuery(baseUrl, `${sql} ASYNC`, { format: 'JSONEachRow' });
  if (!rows.length || !rows[0].id) {
    throw new Error(`Expected async backup/restore id from ClickHouse, got: ${JSON.stringify(rows)}`);
  }
  const opId = rows[0].id;

  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const statusRows = await chQuery(
      baseUrl,
      `SELECT id, status, error, num_files, total_size, uncompressed_size, compressed_size, num_entries, files_read, bytes_read, start_time, end_time, ProfileEvents
       FROM system.backups
       WHERE id = '${opId.replaceAll("'", "''")}'`,
      { format: 'JSONEachRow' },
    );
    if (statusRows.length > 0) {
      const entry = statusRows[0];
      if (entry.status === expectedFinalStatus) {
        return {
          ...entry,
          s3Profile: extractS3ProfileSummary(entry.ProfileEvents),
          durationMs: Date.now() - startedAt,
        };
      }
      if (entry.status.endsWith('_FAILED') || entry.status.endsWith('_CANCELLED')) {
        throw new Error(
          `ClickHouse operation ${opId} failed with status ${entry.status}: ${entry.error || 'unknown error'}`,
        );
      }
    }
    await new Promise((r) => setTimeout(r, 250));
  }
  throw new Error(`Timed out waiting for ClickHouse backup/restore ${opId} after ${timeoutMs}ms`);
}

function splitSqlStatements(sqlText) {
  return sqlText
    .split(/;\s*(?:\r?\n|$)/)
    .map((chunk) =>
      chunk
        .split(/\r?\n/)
        .filter((line) => !line.trim().startsWith('--'))
        .join('\n')
        .trim(),
    )
    .filter(Boolean);
}

function buildPayloadExpr(payloadBytes) {
  // Deterministic high-entropy hex string of exact length `payloadBytes`,
  // constructed from sipHash128 so ZSTD does not collapse parts to trivial size.
  const blocks = Math.max(1, Math.ceil(payloadBytes / 32));
  const parts = [];
  for (let b = 0; b < blocks; b += 1) {
    parts.push(`hex(sipHash128(number, toUInt64(${b + 1}), toUInt64(9001)))`);
  }
  return `substring(concat(${parts.join(', ')}), 1, ${payloadBytes})`;
}

async function seedPhase(
  baseUrl,
  database,
  {
    phase,
    anchorEpochSec,
    logsCount,
    eventsCount,
    logsSeqOffset,
    eventsSeqOffset,
    dayOffsetSec,
    payloadBytes,
    sentinelToken,
  },
) {
  const payloadExpr = buildPayloadExpr(payloadBytes);

  if (logsCount > 0) {
    const insertLogsSql = `
INSERT INTO ${database}.logs
SELECT
    toUInt32((number % 5) + 1) AS project_id,
    arrayElement(['prod', 'staging', 'dev'], (number % 3) + 1) AS env,
    arrayElement(['gateway', 'api', 'loader', 'worker'], (number % 4) + 1) AS service,
    concat('rel-2026.', toString((number % 4) + 1)) AS release,
    fromUnixTimestamp64Nano((toInt64(${anchorEpochSec + dayOffsetSec}) + toInt64((number % 172800))) * 1000000000 + toInt64(number % 1000000), 'UTC') AS ts,
    fromUnixTimestamp64Milli((toInt64(${anchorEpochSec + dayOffsetSec}) + toInt64((number % 172800)) + 1) * 1000, 'UTC') AS ingest_ts,
    toUInt8(if(number % 17 = 0, 9, (number % 5) + 1)) AS severity,
    toUInt64(1000 + (number % 12)) AS template_id,
    toUInt64(2000 + (number % 8)) AS event_id,
    toUInt32(${phase}) AS parser_version,
    concat(
        'request completed status=', toString(200 + (number % 5) * 100),
        ' project=', toString((number % 5) + 1),
        if(number % 10 = 0, ' ${sentinelToken} ', ' '),
        ${payloadExpr}
    ) AS body,
    concat('[', toString(number % 1000), ',"ok"]') AS args,
    toUInt8(number % 2) AS src,
    map('phase', '${phase}', 'shard', toString(number % 2), 'region', 'us-east') AS attrs,
    toUInt64(5000 + (number % 20)) AS callsite_id,
    lower(hex(sipHash128(number, toUInt64(77)))) AS trace_id,
    substring(lower(hex(sipHash128(number, toUInt64(88)))), 1, 16) AS span_id,
    toUInt64(${logsSeqOffset}) + number + 1 AS rec_seq,
    toUInt16(30) AS retention_days
FROM numbers(${logsCount})
`;
    await chQuery(baseUrl, insertLogsSql);
  }

  if (eventsCount > 0) {
    const insertEventsSql = `
INSERT INTO ${database}.events
SELECT
    toUInt32((number % 5) + 1) AS project_id,
    toUInt64(2000 + (number % 8)) AS event_id,
    toUInt64(1000 + (number % 12)) AS template_id,
    toUInt32(${phase}) AS parser_version,
    fromUnixTimestamp64Milli((toInt64(${anchorEpochSec + dayOffsetSec}) + toInt64((number % 604800))) * 1000, 'UTC') AS ts,
    fromUnixTimestamp64Milli((toInt64(${anchorEpochSec + dayOffsetSec}) + toInt64((number % 604800)) + 2) * 1000, 'UTC') AS ingest_ts,
    arrayElement(['prod', 'staging', 'dev'], (number % 3) + 1) AS env,
    arrayElement(['gateway', 'api', 'loader', 'worker'], (number % 4) + 1) AS service,
    concat('rel-2026.', toString((number % 4) + 1)) AS release,
    toUInt8(if(number % 23 = 0, 9, (number % 5) + 1)) AS severity,
    concat('usr_', toString(number % 500)) AS actor,
    concat('acct_', toString(number % 50)) AS account,
    concat('route_', toString(number % 16)) AS s01,
    concat('method_', arrayElement(['GET', 'POST', 'PUT'], (number % 3) + 1)) AS s02,
    '', '', '', '', '', '', '', '', '', '', '', '', '', '', '', '', '', '', '', '', '', '',
    toNullable(toInt64((number % 5000) + 1)) AS i01,
    toNullable(toInt64(number % 100)) AS i02,
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    toNullable(round(toFloat64(number % 1000) / 10.0, 2)) AS f01,
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    toNullable(number % 2 = 0) AS b01,
    NULL, NULL, NULL,
    toNullable(fromUnixTimestamp64Milli((toInt64(${anchorEpochSec + dayOffsetSec}) + toInt64(number % 3600)) * 1000, 'UTC')) AS t01,
    NULL, NULL, NULL,
    map('phase', '${phase}', 'tier', arrayElement(['free', 'pro'], (number % 2) + 1)) AS extra,
    toUInt64(${eventsSeqOffset}) + number + 1 AS rec_seq,
    toUInt32(0) AS gen,
    toUInt8(number % 11 = 0) AS edge,
    toUInt16(396) AS retention_days
FROM numbers(${eventsCount})
`;
    await chQuery(baseUrl, insertEventsSql);

    const insertEventCountsSql = `
INSERT INTO ${database}.event_counts_1m
SELECT
    project_id,
    event_id,
    env,
    toStartOfMinute(toDateTime(ts)) AS minute,
    sumState(toUInt64(1)) AS event_count,
    uniqState(actor) AS distinct_actors
FROM ${database}.events
WHERE rec_seq > ${eventsSeqOffset} AND rec_seq <= ${eventsSeqOffset + eventsCount}
GROUP BY project_id, event_id, env, minute
`;
    await chQuery(baseUrl, insertEventCountsSql);
  }
}

async function captureDatabaseSnapshot(baseUrl, database) {
  const tables = await chQuery(
    baseUrl,
    `SELECT name, engine FROM system.tables WHERE database = '${database}' ORDER BY name`,
    { format: 'JSONEachRow' },
  );

  const [logsSummary] = await chQuery(
    baseUrl,
    `SELECT
        toUInt64(count()) AS row_count,
        toUInt64(min(rec_seq)) AS min_rec_seq,
        toUInt64(max(rec_seq)) AS max_rec_seq,
        toUInt64(sum(length(body))) AS total_body_bytes,
        toString(groupBitXor(cityHash64(
            project_id, env, service, release, ts, ingest_ts, severity,
            template_id, event_id, parser_version, body, args, src,
            toString(attrs), callsite_id, trace_id, span_id, rec_seq, retention_days
        ))) AS content_hash,
        toUInt64(countIf(hasToken(body, 'BindBackupSentinelAlpha'))) AS alpha_token_hits,
        toUInt64(countIf(hasToken(body, 'BindBackupSentinelBeta'))) AS beta_token_hits
     FROM ${database}.logs`,
    { format: 'JSONEachRow' },
  );

  const logsByProject = await chQuery(
    baseUrl,
    `SELECT project_id, toUInt64(count()) AS row_count FROM ${database}.logs GROUP BY project_id ORDER BY project_id`,
    { format: 'JSONEachRow' },
  );

  const [eventsSummary] = await chQuery(
    baseUrl,
    `SELECT
        toUInt64(count()) AS row_count,
        toUInt64(min(rec_seq)) AS min_rec_seq,
        toUInt64(max(rec_seq)) AS max_rec_seq,
        toInt64(sum(coalesce(i01, 0))) AS sum_i01,
        round(sum(coalesce(f01, 0.0)), 2) AS sum_f01,
        toUInt64(countIf(b01 = true)) AS count_b01_true,
        toUInt64(countIf(isNotNull(t01))) AS count_t01_non_null,
        toString(groupBitXor(cityHash64(
            project_id, event_id, template_id, parser_version, ts, ingest_ts,
            env, service, release, severity, actor, account,
            s01, s02, coalesce(i01, -1), coalesce(i02, -1), coalesce(f01, -1.0),
            coalesce(toUInt8(b01), 255), coalesce(toUnixTimestamp64Milli(t01), 0),
            toString(extra), rec_seq, gen, edge, retention_days
        ))) AS content_hash
     FROM ${database}.events`,
    { format: 'JSONEachRow' },
  );

  const eventsByProject = await chQuery(
    baseUrl,
    `SELECT project_id, toUInt64(count()) AS row_count FROM ${database}.events GROUP BY project_id ORDER BY project_id`,
    { format: 'JSONEachRow' },
  );

  const [templateRollup] = await chQuery(
    baseUrl,
    `SELECT
        toUInt64(sum(record_count)) AS total_record_count,
        toUInt64(sum(body_bytes)) AS total_body_bytes
     FROM ${database}.template_counts_1m`,
    { format: 'JSONEachRow' },
  );

  const templateRollupByProject = await chQuery(
    baseUrl,
    `SELECT project_id, toUInt64(sum(record_count)) AS total_record_count, toUInt64(sum(body_bytes)) AS total_body_bytes
     FROM ${database}.template_counts_1m
     GROUP BY project_id
     ORDER BY project_id`,
    { format: 'JSONEachRow' },
  );

  const [eventRollup] = await chQuery(
    baseUrl,
    `SELECT
        toUInt64(sumMerge(event_count)) AS total_event_count,
        toUInt64(uniqMerge(distinct_actors)) AS distinct_actors
     FROM ${database}.event_counts_1m`,
    { format: 'JSONEachRow' },
  );

  const eventRollupByProject = await chQuery(
    baseUrl,
    `SELECT project_id, toUInt64(sumMerge(event_count)) AS total_event_count, toUInt64(uniqMerge(distinct_actors)) AS distinct_actors
     FROM ${database}.event_counts_1m
     GROUP BY project_id
     ORDER BY project_id`,
    { format: 'JSONEachRow' },
  );

  const partsStats = await chQuery(
    baseUrl,
    `SELECT
        table,
        toUInt64(count()) AS active_parts,
        toUInt64(sum(rows)) AS part_rows,
        toUInt64(sum(data_compressed_bytes)) AS compressed_bytes,
        toUInt64(sum(data_uncompressed_bytes)) AS uncompressed_bytes
     FROM system.parts
     WHERE database = '${database}' AND active = 1
     GROUP BY table
     ORDER BY table`,
    { format: 'JSONEachRow' },
  );

  return {
    tables,
    logs: { ...logsSummary, by_project: logsByProject },
    events: { ...eventsSummary, by_project: eventsByProject },
    template_counts_1m: { ...templateRollup, by_project: templateRollupByProject },
    event_counts_1m: { ...eventRollup, by_project: eventRollupByProject },
    parts: partsStats,
  };
}

function compareSnapshots(expected, actual, label) {
  const diffs = [];
  const checkEq = (field, exp, act) => {
    const expStr = JSON.stringify(exp);
    const actStr = JSON.stringify(act);
    if (expStr !== actStr) {
      diffs.push(`${label}.${field}: expected ${expStr}, got ${actStr}`);
    }
  };

  checkEq('tables', expected.tables, actual.tables);
  checkEq('logs.row_count', expected.logs.row_count, actual.logs.row_count);
  checkEq('logs.min_rec_seq', expected.logs.min_rec_seq, actual.logs.min_rec_seq);
  checkEq('logs.max_rec_seq', expected.logs.max_rec_seq, actual.logs.max_rec_seq);
  checkEq('logs.total_body_bytes', expected.logs.total_body_bytes, actual.logs.total_body_bytes);
  checkEq('logs.content_hash', expected.logs.content_hash, actual.logs.content_hash);
  checkEq('logs.alpha_token_hits', expected.logs.alpha_token_hits, actual.logs.alpha_token_hits);
  checkEq('logs.beta_token_hits', expected.logs.beta_token_hits, actual.logs.beta_token_hits);
  checkEq('logs.by_project', expected.logs.by_project, actual.logs.by_project);

  checkEq('events.row_count', expected.events.row_count, actual.events.row_count);
  checkEq('events.min_rec_seq', expected.events.min_rec_seq, actual.events.min_rec_seq);
  checkEq('events.max_rec_seq', expected.events.max_rec_seq, actual.events.max_rec_seq);
  checkEq('events.sum_i01', expected.events.sum_i01, actual.events.sum_i01);
  checkEq('events.sum_f01', expected.events.sum_f01, actual.events.sum_f01);
  checkEq('events.count_b01_true', expected.events.count_b01_true, actual.events.count_b01_true);
  checkEq('events.count_t01_non_null', expected.events.count_t01_non_null, actual.events.count_t01_non_null);
  checkEq('events.content_hash', expected.events.content_hash, actual.events.content_hash);
  checkEq('events.by_project', expected.events.by_project, actual.events.by_project);

  checkEq(
    'template_counts_1m.total_record_count',
    expected.template_counts_1m.total_record_count,
    actual.template_counts_1m.total_record_count,
  );
  checkEq(
    'template_counts_1m.total_body_bytes',
    expected.template_counts_1m.total_body_bytes,
    actual.template_counts_1m.total_body_bytes,
  );
  checkEq(
    'template_counts_1m.by_project',
    expected.template_counts_1m.by_project,
    actual.template_counts_1m.by_project,
  );

  checkEq(
    'event_counts_1m.total_event_count',
    expected.event_counts_1m.total_event_count,
    actual.event_counts_1m.total_event_count,
  );
  checkEq(
    'event_counts_1m.distinct_actors',
    expected.event_counts_1m.distinct_actors,
    actual.event_counts_1m.distinct_actors,
  );
  checkEq(
    'event_counts_1m.by_project',
    expected.event_counts_1m.by_project,
    actual.event_counts_1m.by_project,
  );

  return { ok: diffs.length === 0, diffs };
}

export async function collectMachineInfo() {
  const dockerVersionRes = await docker(['version', '--format', '{{.Server.Version}}'], {
    allowFail: true,
  });
  return {
    platform: `${os.platform()} ${os.release()}`,
    arch: os.arch(),
    cpuModel: os.cpus()[0]?.model || 'unknown',
    cpuCount: os.cpus().length,
    memoryGiB: Number((os.totalmem() / 1024 ** 3).toFixed(1)),
    nodeVersion: process.version,
    dockerServerVersion: dockerVersionRes.ok ? dockerVersionRes.stdout : 'unavailable',
  };
}

export function formatBytes(bytes) {
  const n = Number(bytes || 0);
  if (n < 1024) return `${n} B`;
  if (n < 1024 ** 2) return `${(n / 1024).toFixed(2)} KiB`;
  if (n < 1024 ** 3) return `${(n / 1024 ** 2).toFixed(2)} MiB`;
  return `${(n / 1024 ** 3).toFixed(2)} GiB`;
}

export async function runBackupGate({
  runId,
  database,
  clickhouseImage,
  minioImage,
  workload,
  targetConfig,
  commandDisplay,
  keepOnFail = false,
  log = (msg) => console.error(msg),
}) {
  const startedAt = new Date();
  const safeRunTag = runId.toLowerCase().replace(/[^a-z0-9-]/g, '');
  const networkName = `bind-backup-net-${safeRunTag}`;
  const minioContainer = `bind-backup-minio-${safeRunTag}`;
  const sourceContainer = `bind-backup-ch-src-${safeRunTag}`;
  const targetContainer = `bind-backup-ch-dst-${safeRunTag}`;

  const secretValues = [targetConfig.accessKeyId, targetConfig.secretAccessKey];
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), `bind-backup-gate-${safeRunTag}-`));
  await fs.chmod(tempDir, 0o700);

  const serverXmlPath = path.join(tempDir, 'bind_backup_s3.xml');
  const usersXmlPath = path.join(tempDir, 'bind_backup_settings.xml');

  const cleanupContainers = [sourceContainer, targetContainer];
  if (targetConfig.target === 'minio') {
    cleanupContainers.push(minioContainer);
  }

  let succeeded = false;
  let cleaned = false;
  const cleanup = async () => {
    if (cleaned) return;
    cleaned = true;
    if (!succeeded && keepOnFail) {
      log(`[backup-gate] --keep-on-fail active; retaining containers (${cleanupContainers.join(', ')}) and ${tempDir}`);
      return;
    }
    for (const name of cleanupContainers) {
      await docker(['rm', '-f', name], { allowFail: true });
    }
    await docker(['network', 'rm', networkName], { allowFail: true });
    await fs.rm(tempDir, { recursive: true, force: true }).catch(() => {});
  };

  const onSignal = async (sig) => {
    log(`[backup-gate] Received ${sig}, cleaning up disposable containers...`);
    await cleanup();
    process.exit(130);
  };
  process.once('SIGINT', onSignal);
  process.once('SIGTERM', onSignal);

  try {
    const machine = await collectMachineInfo();
    const serverXml = renderClickHouseServerConfigXml(targetConfig, { redact: false });
    const usersXml = renderClickHouseUsersConfigXml(targetConfig);
    await fs.writeFile(serverXmlPath, serverXml, { mode: 0o644 });
    await fs.writeFile(usersXmlPath, usersXml, { mode: 0o644 });

    log(`[backup-gate] Run ID: ${runId}`);
    log(`[backup-gate] Target: ${targetConfig.providerLabel} (${targetConfig.endpointDisplay}/${targetConfig.bucket}/${targetConfig.prefix})`);
    log(`[backup-gate] Creating isolated Docker network ${networkName}...`);
    await docker(['network', 'create', '--label', 'bind.gate=backup', '--label', `bind.run_id=${runId}`, networkName]);

    let hostS3Endpoint = targetConfig.endpoint;
    if (targetConfig.target === 'minio') {
      log(`[backup-gate] Starting disposable MinIO (${minioImage})...`);
      await docker([
        'run',
        '-d',
        '--name',
        minioContainer,
        '--network',
        networkName,
        '--label',
        'bind.gate=backup',
        '--label',
        `bind.run_id=${runId}`,
        '-p',
        '127.0.0.1::9000',
        '-e',
        `MINIO_ROOT_USER=${targetConfig.accessKeyId}`,
        '-e',
        `MINIO_ROOT_PASSWORD=${targetConfig.secretAccessKey}`,
        minioImage,
        'server',
        '/data',
      ]);
      const minioPort = await getPublishedPort(minioContainer, 9000);
      hostS3Endpoint = `http://127.0.0.1:${minioPort}`;
      await waitForHttpOk(`${hostS3Endpoint}/minio/health/ready`, {
        timeoutMs: 45_000,
        label: 'MinIO /minio/health/ready',
      });
      await ensureBucket({
        endpoint: hostS3Endpoint,
        region: targetConfig.region,
        bucket: targetConfig.bucket,
        accessKeyId: targetConfig.accessKeyId,
        secretAccessKey: targetConfig.secretAccessKey,
      });
      log(`[backup-gate] MinIO ready at ${hostS3Endpoint}; bucket "${targetConfig.bucket}" ensured.`);
    }

    const startClickHouse = async (containerName) => {
      await docker([
        'run',
        '-d',
        '--name',
        containerName,
        '--network',
        networkName,
        '--label',
        'bind.gate=backup',
        '--label',
        `bind.run_id=${runId}`,
        '-p',
        '127.0.0.1::8123',
        '-e',
        'CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1',
        '-v',
        `${serverXmlPath}:/etc/clickhouse-server/config.d/bind_backup_s3.xml:ro`,
        '-v',
        `${usersXmlPath}:/etc/clickhouse-server/users.d/zz_bind_backup_settings.xml:ro`,
        clickhouseImage,
      ]);
      const httpPort = await getPublishedPort(containerName, 8123);
      const url = `http://127.0.0.1:${httpPort}`;
      await waitForHttpOk(`${url}/ping`, { timeoutMs: 60_000, label: `${containerName} /ping` });
      return url;
    };

    log(`[backup-gate] Starting source and empty target ClickHouse nodes (${clickhouseImage})...`);
    const [sourceUrl, targetUrl] = await Promise.all([
      startClickHouse(sourceContainer),
      startClickHouse(targetContainer),
    ]);

    const sourceVersion = assertPinnedClickHouseVersion(await chQuery(sourceUrl, 'SELECT version()'));
    const targetVersion = assertPinnedClickHouseVersion(await chQuery(targetUrl, 'SELECT version()'));
    log(`[backup-gate] ClickHouse versions verified on pinned ${PINNED_CLICKHOUSE_LINE} line: source=${sourceVersion}, target=${targetVersion}`);

    // Verify empty target node starts with zero tables in target database.
    const targetInitialTables = Number.parseInt(
      await chQuery(targetUrl, `SELECT count() FROM system.tables WHERE database = '${database}'`),
      10,
    );
    if (targetInitialTables !== 0) {
      throw new Error(`Expected empty target node to have 0 tables in "${database}", found ${targetInitialTables}`);
    }

    // Apply Bind schema on source node.
    const schemaTemplate = await fs.readFile(SCHEMA_SQL_PATH, 'utf8');
    const schemaSql = schemaTemplate.replaceAll('{{DATABASE}}', database);
    const statements = splitSqlStatements(schemaSql);
    for (const stmt of statements) {
      await chQuery(sourceUrl, stmt);
    }

    // Anchor synthetic timestamps 5 days before run start so every row stays inside the 30-day logs TTL.
    const anchorEpochSec = Math.floor(Date.now() / 1000) - 5 * 86_400;

    // Phase 1: seed baseline dataset.
    log(
      `[backup-gate] Seeding Phase 1 baseline: logs=${workload.logsPhase1}, events=${workload.eventsPhase1}, payloadBytes=${workload.payloadBytes}...`,
    );
    const seed1Start = Date.now();
    await seedPhase(sourceUrl, database, {
      phase: 1,
      anchorEpochSec,
      logsCount: workload.logsPhase1,
      eventsCount: workload.eventsPhase1,
      logsSeqOffset: 0,
      eventsSeqOffset: 0,
      dayOffsetSec: 0,
      payloadBytes: workload.payloadBytes,
      sentinelToken: 'BindBackupSentinelAlpha',
    });
    const seed1Ms = Date.now() - seed1Start;
    const phase1Source = await captureDatabaseSnapshot(sourceUrl, database);

    // Sanity check MV populated template_counts_1m with exact logs count.
    if (String(phase1Source.template_counts_1m.total_record_count) !== String(phase1Source.logs.row_count)) {
      throw new Error(
        `Source MV mismatch in Phase 1: template_counts_1m=${phase1Source.template_counts_1m.total_record_count} vs logs=${phase1Source.logs.row_count}`,
      );
    }

    const sqlOps = renderBackupSql(database);

    // Full backup to S3.
    log(`[backup-gate] Running FULL backup: ${sqlOps.fullBackup}`);
    const fullBackup = await runAsyncBackupOrRestore(sourceUrl, sqlOps.fullBackup, 'BACKUP_CREATED');
    const fullS3Stats = await listPrefixStats({
      endpoint: hostS3Endpoint,
      region: targetConfig.region,
      bucket: targetConfig.bucket,
      prefix: `${targetConfig.prefix}/full/`,
      accessKeyId: targetConfig.accessKeyId,
      secretAccessKey: targetConfig.secretAccessKey,
    });
    log(
      `[backup-gate] Full backup created in ${fullBackup.durationMs}ms (S3 objects=${fullS3Stats.objectCount}, S3 bytes=${formatBytes(fullS3Stats.totalBytes)}, max object=${formatBytes(fullS3Stats.maxObjectBytes)}, multipart uploads=${fullBackup.s3Profile.s3CreateMultipartUpload}).`,
    );

    // Phase 2: seed incremental delta + run lightweight DELETE on events.
    log(
      `[backup-gate] Seeding Phase 2 incremental delta: logs=+${workload.logsPhase2}, events=+${workload.eventsPhase2} + lightweight DELETE...`,
    );
    const seed2Start = Date.now();
    await seedPhase(sourceUrl, database, {
      phase: 2,
      anchorEpochSec,
      logsCount: workload.logsPhase2,
      eventsCount: workload.eventsPhase2,
      logsSeqOffset: workload.logsPhase1,
      eventsSeqOffset: workload.eventsPhase1,
      dayOffsetSec: 2 * 86_400,
      payloadBytes: workload.payloadBytes,
      sentinelToken: 'BindBackupSentinelBeta',
    });

    const deletedCandidates = Number.parseInt(
      await chQuery(
        sourceUrl,
        `SELECT count() FROM ${database}.events WHERE project_id = 3 AND severity = 9`,
      ),
      10,
    );
    await chQuery(
      sourceUrl,
      `DELETE FROM ${database}.events WHERE project_id = 3 AND severity = 9`,
      { params: { lightweight_deletes_sync: 2 } },
    );
    const seed2Ms = Date.now() - seed2Start;
    const phase2Source = await captureDatabaseSnapshot(sourceUrl, database);

    // Incremental backup to S3 using base_backup.
    log(`[backup-gate] Running INCREMENTAL backup: ${sqlOps.incrementalBackup}`);
    const incrBackup = await runAsyncBackupOrRestore(
      sourceUrl,
      sqlOps.incrementalBackup,
      'BACKUP_CREATED',
    );
    const incrS3Stats = await listPrefixStats({
      endpoint: hostS3Endpoint,
      region: targetConfig.region,
      bucket: targetConfig.bucket,
      prefix: `${targetConfig.prefix}/incremental/`,
      accessKeyId: targetConfig.accessKeyId,
      secretAccessKey: targetConfig.secretAccessKey,
    });
    log(
      `[backup-gate] Incremental backup created in ${incrBackup.durationMs}ms (S3 objects=${incrS3Stats.objectCount}, S3 bytes=${formatBytes(incrS3Stats.totalBytes)}).`,
    );

    // Restore 1: Standalone full backup into empty target node under `<db>_full`.
    log(`[backup-gate] Restoring FULL backup into empty target node: ${sqlOps.restoreFull}`);
    const fullRestore = await runAsyncBackupOrRestore(targetUrl, sqlOps.restoreFull, 'RESTORED');
    const fullRestoredSnapshot = await captureDatabaseSnapshot(targetUrl, `${database}_full`);
    const fullComparison = compareSnapshots(phase1Source, fullRestoredSnapshot, 'full_restore');

    // Restore 2: Incremental chain into empty target database `<db>`.
    log(`[backup-gate] Restoring INCREMENTAL backup chain into empty target node: ${sqlOps.restoreIncremental}`);
    const incrRestore = await runAsyncBackupOrRestore(targetUrl, sqlOps.restoreIncremental, 'RESTORED');
    const incrRestoredSnapshot = await captureDatabaseSnapshot(targetUrl, database);
    const incrComparison = compareSnapshots(phase2Source, incrRestoredSnapshot, 'incremental_restore');

    const multipartExercised =
      fullBackup.s3Profile.s3CreateMultipartUpload > 0 ||
      (targetConfig.strictUploadPartSize > 0 &&
        fullS3Stats.maxObjectBytes > targetConfig.maxSinglePartUploadSize);

    const allChecksPassed =
      fullComparison.ok &&
      incrComparison.ok &&
      deletedCandidates > 0 &&
      Number(phase2Source.events.row_count) ===
        workload.eventsPhase1 + workload.eventsPhase2 - deletedCandidates;

    if (!allChecksPassed) {
      const extraErrs = [];
      if (deletedCandidates <= 0) {
        extraErrs.push('lightweight DELETE matched 0 rows');
      }
      const expectedAfterDelete = workload.eventsPhase1 + workload.eventsPhase2 - deletedCandidates;
      if (Number(phase2Source.events.row_count) !== expectedAfterDelete) {
        extraErrs.push(
          `phase2 events row_count=${phase2Source.events.row_count} != expected ${expectedAfterDelete} after lightweight DELETE`,
        );
      }
      throw new Error(
        `Verification mismatch:\n${[...fullComparison.diffs, ...incrComparison.diffs, ...extraErrs].join('\n')}`,
      );
    }

    succeeded = true;

    const result = {
      gate: 'T0.3.9',
      name: 'backup',
      runId,
      timestampUtc: startedAt.toISOString(),
      completedAtUtc: new Date().toISOString(),
      command: redactSecrets(commandDisplay, secretValues),
      machine,
      clickhouse: {
        pinnedLine: PINNED_CLICKHOUSE_LINE,
        image: clickhouseImage,
        sourceVersion,
        targetVersion,
      },
      target: {
        id: targetConfig.target,
        providerLabel: targetConfig.providerLabel,
        isRemote: targetConfig.isRemote,
        endpoint: targetConfig.endpointDisplay,
        bucket: targetConfig.bucket,
        prefix: targetConfig.prefix,
        region: targetConfig.region,
        strictUploadPartSize: targetConfig.strictUploadPartSize,
        maxSinglePartUploadSize: targetConfig.maxSinglePartUploadSize,
        disableChecksum: targetConfig.disableChecksum,
        checkObjectsAfterUpload: targetConfig.checkObjectsAfterUpload,
        allowS3NativeCopy: targetConfig.allowS3NativeCopy,
        minioImage: targetConfig.target === 'minio' ? minioImage : null,
      },
      workload,
      checks: {
        targetStartedEmpty: targetInitialTables === 0,
        pinnedLine263Verified: true,
        lightweightDeleteRowsRemoved: deletedCandidates,
        multipartUploadExercised: multipartExercised,
        fullRestoreExactMatch: fullComparison.ok,
        incrementalRestoreExactMatch: incrComparison.ok,
        fullDiffs: fullComparison.diffs,
        incrementalDiffs: incrComparison.diffs,
      },
      timingsMs: {
        seedPhase1: seed1Ms,
        fullBackup: fullBackup.durationMs,
        seedPhase2: seed2Ms,
        incrementalBackup: incrBackup.durationMs,
        fullRestore: fullRestore.durationMs,
        incrementalRestore: incrRestore.durationMs,
        total: Date.now() - startedAt.getTime(),
      },
      backups: {
        full: {
          status: fullBackup.status,
          numFiles: Number(fullBackup.num_files || 0),
          totalSizeBytes: Number(fullBackup.total_size || 0),
          uncompressedBytes: Number(fullBackup.uncompressed_size || 0),
          compressedBytes: Number(fullBackup.compressed_size || 0),
          s3ObjectCount: fullS3Stats.objectCount,
          s3TotalBytes: fullS3Stats.totalBytes,
          s3MaxObjectBytes: fullS3Stats.maxObjectBytes,
          s3Profile: fullBackup.s3Profile,
        },
        incremental: {
          status: incrBackup.status,
          numFiles: Number(incrBackup.num_files || 0),
          totalSizeBytes: Number(incrBackup.total_size || 0),
          uncompressedBytes: Number(incrBackup.uncompressed_size || 0),
          compressedBytes: Number(incrBackup.compressed_size || 0),
          s3ObjectCount: incrS3Stats.objectCount,
          s3TotalBytes: incrS3Stats.totalBytes,
          s3MaxObjectBytes: incrS3Stats.maxObjectBytes,
          s3Profile: incrBackup.s3Profile,
        },
      },
      restores: {
        full: {
          status: fullRestore.status,
          filesRead: Number(fullRestore.files_read || 0),
          bytesRead: Number(fullRestore.bytes_read || 0),
          s3Profile: fullRestore.s3Profile,
        },
        incremental: {
          status: incrRestore.status,
          filesRead: Number(incrRestore.files_read || 0),
          bytesRead: Number(incrRestore.bytes_read || 0),
          s3Profile: incrRestore.s3Profile,
        },
      },
      snapshots: {
        phase1Source,
        fullRestored: fullRestoredSnapshot,
        phase2Source,
        incrementalRestored: incrRestoredSnapshot,
      },
      verdict: computeVerdict(targetConfig.target, allChecksPassed),
    };

    return result;
  } catch (err) {
    err.message = redactSecrets(err.message, secretValues);
    throw err;
  } finally {
    process.removeListener('SIGINT', onSignal);
    process.removeListener('SIGTERM', onSignal);
    await cleanup();
  }
}

export function computeVerdict(targetId, passed) {
  if (!passed) {
    return {
      localExecutionStatus: 'FAIL',
      overallGateStatus: 'FAIL',
      summaryLine: `FAIL (${targetId})`,
    };
  }
  if (targetId === 'minio') {
    return {
      localExecutionStatus: 'PASS',
      overallGateStatus: 'PENDING_LIVE_ENDPOINT',
      summaryLine:
        'LOCAL PASS (disposable MinIO) / LIVE GATE PENDING (Cloudflare R2 `us` jurisdiction endpoint not provisioned yet; T0.4.1 required)',
    };
  }
  if (targetId === 'r2') {
    return {
      localExecutionStatus: 'PASS',
      overallGateStatus: 'PASS',
      summaryLine: 'PASS (Cloudflare R2 `us` jurisdiction)',
    };
  }
  if (targetId === 'ovh') {
    return {
      localExecutionStatus: 'PASS',
      overallGateStatus: 'PASS_FALLBACK_OVH',
      summaryLine: 'PASS (OVHcloud US Object Storage fallback)',
    };
  }
  return {
    localExecutionStatus: 'PASS',
    overallGateStatus: 'PASS_CUSTOM_S3',
    summaryLine: 'PASS (custom S3-compatible endpoint)',
  };
}

export function renderMarkdownReport(result) {
  const p1 = result.snapshots.phase1Source;
  const rFull = result.snapshots.fullRestored;
  const p2 = result.snapshots.phase2Source;
  const rIncr = result.snapshots.incrementalRestored;

  const isLocalOnly = result.target.id === 'minio';
  const r2StatusRow =
    result.target.id === 'r2'
      ? `**${result.verdict.localExecutionStatus}**`
      : '**NOT RUN (missing live R2 credentials / bucket — founder step T0.4.1)**';
  const ovhStatusRow =
    result.target.id === 'ovh'
      ? `**${result.verdict.localExecutionStatus}**`
      : '**NOT RUN (fallback only if R2 fails; missing live OVHcloud US Object Storage credentials)**';

  const lines = [
    '# Backup Gate Report (T0.3.9)',
    '',
    `- **Verdict:** ${result.verdict.summaryLine}`,
    `- **Plan references:** \`docs/plan/15-reliability-operations.md\` (§15 Backups, restore drills and recovery objectives) and \`docs/plan/21-task-breakdown.md\` (§21 T0.3.9 Backup gate)`,
    `- **Run ID:** \`${result.runId}\``,
    `- **Timestamp (UTC):** ${result.timestampUtc}`,
    `- **Command:** \`${result.command}\``,
    '',
    '## Target Matrix',
    '',
    '| Target | Purpose | Status |',
    '| --- | --- | --- |',
    `| Disposable local MinIO (\`--target minio\`) | Offline reproducible harness verification | ${result.target.id === 'minio' ? `**${result.verdict.localExecutionStatus}**` : 'Supported (not target of this run)'} |`,
    `| Cloudflare R2 \`us\` jurisdiction (\`--target r2\`) | Primary production backup store (§15) | ${r2StatusRow} |`,
    `| OVHcloud US Object Storage (\`--target ovh\`) | Fallback backup store at $8.11/TB-month if R2 fails (§15, T0.3.9) | ${ovhStatusRow} |`,
    '',
    '## Machine & Pinned Versions',
    '',
    '| Field | Value |',
    '| --- | --- |',
    `| Host OS / Arch | ${result.machine.platform} (${result.machine.arch}) |`,
    `| CPU / Memory | ${result.machine.cpuCount} x ${result.machine.cpuModel}, ${result.machine.memoryGiB} GiB RAM |`,
    `| Docker Engine | ${result.machine.dockerServerVersion} |`,
    `| Node.js | ${result.machine.nodeVersion} |`,
    `| ClickHouse pinned line | \`${result.clickhouse.pinnedLine}\` LTS (\`${result.clickhouse.image}\`) |`,
    `| ClickHouse source / target version | \`${result.clickhouse.sourceVersion}\` / \`${result.clickhouse.targetVersion}\` |`,
    `| S3 target | ${result.target.providerLabel} (\`${result.target.endpoint}/${result.target.bucket}/${result.target.prefix}\`, region \`${result.target.region}\`) |`,
    ...(result.target.minioImage ? [`| MinIO pinned image | \`${result.target.minioImage}\` |`] : []),
    `| S3 backup settings | \`allow_s3_native_copy=${result.target.allowS3NativeCopy}\`, \`s3_strict_upload_part_size=${result.target.strictUploadPartSize}\`, \`s3_max_single_part_upload_size=${result.target.maxSinglePartUploadSize}\`, \`s3_disable_checksum=${result.target.disableChecksum ? 1 : 0}\`, \`s3_check_objects_after_upload=${result.target.checkObjectsAfterUpload ? 1 : 0}\` |`,
    '',
    '## Workload & Backup/Restore Telemetry',
    '',
    '| Step | Status | Duration | Files / S3 Objects | Stored / Read Bytes | Max S3 Object / Multipart |',
    '| --- | --- | ---: | ---: | ---: | ---: |',
    `| Phase 1 seed (\`logs=${result.workload.logsPhase1.toLocaleString('en-US')}\`, \`events=${result.workload.eventsPhase1.toLocaleString('en-US')}\`, \`payload=${result.workload.payloadBytes}B\`) | OK | ${result.timingsMs.seedPhase1} ms | — | — | — |`,
    `| Full backup (\`BACKUP DATABASE ... TO S3(bind_backup_full)\`) | \`${result.backups.full.status}\` | ${result.timingsMs.fullBackup} ms | ${result.backups.full.numFiles} / ${result.backups.full.s3ObjectCount} | ${formatBytes(result.backups.full.s3TotalBytes)} (${result.backups.full.s3TotalBytes.toLocaleString('en-US')} B) | ${formatBytes(result.backups.full.s3MaxObjectBytes)} (MPU=${result.backups.full.s3Profile.s3CreateMultipartUpload}, parts=${result.backups.full.s3Profile.s3UploadPart}) |`,
    `| Phase 2 delta (\`logs=+${result.workload.logsPhase2.toLocaleString('en-US')}\`, \`events=+${result.workload.eventsPhase2.toLocaleString('en-US')}\`, lightweight \`DELETE\` removed ${result.checks.lightweightDeleteRowsRemoved.toLocaleString('en-US')} rows) | OK | ${result.timingsMs.seedPhase2} ms | — | — | — |`,
    `| Incremental backup (\`base_backup = S3(bind_backup_full)\`) | \`${result.backups.incremental.status}\` | ${result.timingsMs.incrementalBackup} ms | ${result.backups.incremental.numFiles} / ${result.backups.incremental.s3ObjectCount} | ${formatBytes(result.backups.incremental.s3TotalBytes)} (${result.backups.incremental.s3TotalBytes.toLocaleString('en-US')} B) | ${formatBytes(result.backups.incremental.s3MaxObjectBytes)} (MPU=${result.backups.incremental.s3Profile.s3CreateMultipartUpload}, parts=${result.backups.incremental.s3Profile.s3UploadPart}) |`,
    `| Standalone full restore into empty target node (\`<db>_full\`) | \`${result.restores.full.status}\` | ${result.timingsMs.fullRestore} ms | ${result.restores.full.filesRead} read | ${formatBytes(result.restores.full.bytesRead)} (${result.restores.full.bytesRead.toLocaleString('en-US')} B) | — |`,
    `| Incremental chain restore into empty target node (\`<db>\`) | \`${result.restores.incremental.status}\` | ${result.timingsMs.incrementalRestore} ms | ${result.restores.incremental.filesRead} read | ${formatBytes(result.restores.incremental.bytesRead)} (${result.restores.incremental.bytesRead.toLocaleString('en-US')} B) | — |`,
    '',
    '## Exact Row-Count & Content Verification',
    '',
    '### 1. Standalone Full Backup Restore (Phase 1 Baseline)',
    '',
    '| Table / Metric | Source (Phase 1) | Restored (`_full` on empty node) | Match |',
    '| --- | ---: | ---: | --- |',
    `| \`logs\` rows | ${Number(p1.logs.row_count).toLocaleString('en-US')} | ${Number(rFull.logs.row_count).toLocaleString('en-US')} | ${p1.logs.row_count === rFull.logs.row_count ? 'EXACT' : 'MISMATCH'} |`,
    `| \`logs\` XOR content hash (\`cityHash64\`) | \`${p1.logs.content_hash}\` | \`${rFull.logs.content_hash}\` | ${p1.logs.content_hash === rFull.logs.content_hash ? 'EXACT' : 'MISMATCH'} |`,
    `| \`logs\` \`text\` index hits (Alpha / Beta) | ${p1.logs.alpha_token_hits} / ${p1.logs.beta_token_hits} | ${rFull.logs.alpha_token_hits} / ${rFull.logs.beta_token_hits} | ${p1.logs.alpha_token_hits === rFull.logs.alpha_token_hits && p1.logs.beta_token_hits === rFull.logs.beta_token_hits ? 'EXACT' : 'MISMATCH'} |`,
    `| \`events\` rows | ${Number(p1.events.row_count).toLocaleString('en-US')} | ${Number(rFull.events.row_count).toLocaleString('en-US')} | ${p1.events.row_count === rFull.events.row_count ? 'EXACT' : 'MISMATCH'} |`,
    `| \`events\` XOR content hash (\`cityHash64\`) | \`${p1.events.content_hash}\` | \`${rFull.events.content_hash}\` | ${p1.events.content_hash === rFull.events.content_hash ? 'EXACT' : 'MISMATCH'} |`,
    `| \`template_counts_1m\` MV sum (\`record_count\`) | ${Number(p1.template_counts_1m.total_record_count).toLocaleString('en-US')} | ${Number(rFull.template_counts_1m.total_record_count).toLocaleString('en-US')} | ${p1.template_counts_1m.total_record_count === rFull.template_counts_1m.total_record_count ? 'EXACT' : 'MISMATCH'} |`,
    `| \`event_counts_1m\` merged count / \`uniqMerge(actor)\` | ${Number(p1.event_counts_1m.total_event_count).toLocaleString('en-US')} / ${p1.event_counts_1m.distinct_actors} | ${Number(rFull.event_counts_1m.total_event_count).toLocaleString('en-US')} / ${rFull.event_counts_1m.distinct_actors} | ${p1.event_counts_1m.total_event_count === rFull.event_counts_1m.total_event_count && p1.event_counts_1m.distinct_actors === rFull.event_counts_1m.distinct_actors ? 'EXACT' : 'MISMATCH'} |`,
    '',
    '### 2. Incremental Backup Chain Restore (Phase 1 + Phase 2 Delta + Lightweight Delete)',
    '',
    '| Table / Metric | Source (Phase 2) | Restored (empty target node) | Match |',
    '| --- | ---: | ---: | --- |',
    `| \`logs\` rows | ${Number(p2.logs.row_count).toLocaleString('en-US')} | ${Number(rIncr.logs.row_count).toLocaleString('en-US')} | ${p2.logs.row_count === rIncr.logs.row_count ? 'EXACT' : 'MISMATCH'} |`,
    `| \`logs\` \`rec_seq\` range | ${p2.logs.min_rec_seq}..${p2.logs.max_rec_seq} | ${rIncr.logs.min_rec_seq}..${rIncr.logs.max_rec_seq} | ${p2.logs.min_rec_seq === rIncr.logs.min_rec_seq && p2.logs.max_rec_seq === rIncr.logs.max_rec_seq ? 'EXACT' : 'MISMATCH'} |`,
    `| \`logs\` XOR content hash (\`cityHash64\`) | \`${p2.logs.content_hash}\` | \`${rIncr.logs.content_hash}\` | ${p2.logs.content_hash === rIncr.logs.content_hash ? 'EXACT' : 'MISMATCH'} |`,
    `| \`logs\` \`text\` index hits (Alpha / Beta) | ${p2.logs.alpha_token_hits} / ${p2.logs.beta_token_hits} | ${rIncr.logs.alpha_token_hits} / ${rIncr.logs.beta_token_hits} | ${p2.logs.alpha_token_hits === rIncr.logs.alpha_token_hits && p2.logs.beta_token_hits === rIncr.logs.beta_token_hits ? 'EXACT' : 'MISMATCH'} |`,
    `| \`events\` rows (after ${result.checks.lightweightDeleteRowsRemoved.toLocaleString('en-US')} lightweight-deleted rows) | ${Number(p2.events.row_count).toLocaleString('en-US')} | ${Number(rIncr.events.row_count).toLocaleString('en-US')} | ${p2.events.row_count === rIncr.events.row_count ? 'EXACT' : 'MISMATCH'} |`,
    `| \`events\` slot sums (\`sum(i01)\` / \`sum(f01)\` / \`b01=true\`) | ${p2.events.sum_i01} / ${p2.events.sum_f01} / ${p2.events.count_b01_true} | ${rIncr.events.sum_i01} / ${rIncr.events.sum_f01} / ${rIncr.events.count_b01_true} | ${p2.events.sum_i01 === rIncr.events.sum_i01 && p2.events.sum_f01 === rIncr.events.sum_f01 && p2.events.count_b01_true === rIncr.events.count_b01_true ? 'EXACT' : 'MISMATCH'} |`,
    `| \`events\` XOR content hash (\`cityHash64\`) | \`${p2.events.content_hash}\` | \`${rIncr.events.content_hash}\` | ${p2.events.content_hash === rIncr.events.content_hash ? 'EXACT' : 'MISMATCH'} |`,
    `| \`template_counts_1m\` MV sum (\`record_count\` / \`body_bytes\`) | ${Number(p2.template_counts_1m.total_record_count).toLocaleString('en-US')} / ${Number(p2.template_counts_1m.total_body_bytes).toLocaleString('en-US')} | ${Number(rIncr.template_counts_1m.total_record_count).toLocaleString('en-US')} / ${Number(rIncr.template_counts_1m.total_body_bytes).toLocaleString('en-US')} | ${p2.template_counts_1m.total_record_count === rIncr.template_counts_1m.total_record_count && p2.template_counts_1m.total_body_bytes === rIncr.template_counts_1m.total_body_bytes ? 'EXACT' : 'MISMATCH'} |`,
    `| \`event_counts_1m\` merged count / \`uniqMerge(actor)\` | ${Number(p2.event_counts_1m.total_event_count).toLocaleString('en-US')} / ${p2.event_counts_1m.distinct_actors} | ${Number(rIncr.event_counts_1m.total_event_count).toLocaleString('en-US')} / ${rIncr.event_counts_1m.distinct_actors} | ${p2.event_counts_1m.total_event_count === rIncr.event_counts_1m.total_event_count && p2.event_counts_1m.distinct_actors === rIncr.event_counts_1m.distinct_actors ? 'EXACT' : 'MISMATCH'} |`,
    '',
    '### 3. Additional Assertions',
    '',
    `- Empty target node verified before restore (\`system.tables\` count = 0): **${result.checks.targetStartedEmpty ? 'PASS' : 'FAIL'}**`,
    `- ClickHouse \`26.3\` LTS version pin verified on both source and target nodes: **${result.checks.pinnedLine263Verified ? 'PASS' : 'FAIL'}**`,
    `- Equal-size multipart upload path exercised (\`S3CreateMultipartUpload > 0\`): **${result.checks.multipartUploadExercised ? 'YES' : 'NO (scale below part threshold)'}**`,
    `- Lightweight \`DELETE\` mask preserved across incremental backup + restore: **PASS** (${result.checks.lightweightDeleteRowsRemoved.toLocaleString('en-US')} rows remained deleted)`,
    `- Materialized View (\`template_counts_1m_mv\`) did not double-count on \`RESTORE\`: **PASS** (${Number(rIncr.template_counts_1m.total_record_count).toLocaleString('en-US')} == ${Number(rIncr.logs.row_count).toLocaleString('en-US')})`,
    `- HyperLogLog aggregate states (\`AggregateFunction(uniq, String)\` in \`event_counts_1m\`) survived backup + restore: **PASS**`,
    '',
    '## Limitations & Missing Live Endpoint Disclosure',
    '',
    ...(isLocalOnly
      ? [
          '- **Live Cloudflare R2 (`us` jurisdiction) endpoint not tested yet:** No Cloudflare R2 account, `us`-jurisdiction `backups` bucket, or API credentials exist in this environment (founder step **T0.4.1**). Local MinIO validates ClickHouse `26.3.72.6` `BACKUP ... TO S3` / `base_backup` / `RESTORE ... FROM S3`, named collections, strict multipart upload sizing, lightweight-delete masks, `text` index preservation, MV non-duplication, and HLL rollup restoration, **but MinIO cannot certify Cloudflare R2 S3 API quirks** (no tagging/versioning/object lock, composite checksum behavior, 1 write/s per key limit, strict equal-size multipart enforcement).',
          '- **Live OVHcloud US Object Storage fallback not tested yet:** No OVHcloud US S3 endpoint/credentials exist in this environment. Per §15 and T0.3.9, if the live R2 multi-GB run fails, repeat the exact harness with `--target ovh` and record the outcome here.',
          '- **Multi-GB scale pending live run:** This local disposable run used the `standard` scale preset to complete deterministically on a developer workstation. Before closing T0.3.9 and entering Private Beta (§15), run `--scale multi-gb` against the live R2 `us` bucket (and OVHcloud fallback if R2 fails).',
          '- **Single-node `MergeTree` vs production `ReplicatedMergeTree`:** Local disposable verification uses single-node `MergeTree` / `SummingMergeTree` / `AggregatingMergeTree` per §6 ("A single-node ClickHouse container runs the same DDL (A5)"). Production multi-replica Keeper/replication behavior is covered during staging setup (E0.4) and quarterly restore drills (§15).',
        ]
      : [
          `- Executed against **${result.target.providerLabel}** (\`${result.target.endpoint}/${result.target.bucket}/${result.target.prefix}\`).`,
          '- Single-node `MergeTree` containers were used to isolate ClickHouse `BACKUP ... TO S3` / `RESTORE ... FROM S3` compatibility with the object store.',
        ]),
    '',
    '## How to Run Against Live R2 or OVHcloud Fallback',
    '',
    'See `evals/gates/backup/README.md` and `evals/gates/backup/.env.example` for all configuration variables.',
    '',
    '```bash',
    '# 1. Local disposable MinIO verification (no credentials, fully offline):',
    'node evals/gates/backup/run.mjs --target minio --scale standard --write-report docs/gates/backup.md',
    '',
    '# 2. Live Cloudflare R2 (us jurisdiction, multi-GB scale per §15):',
    '#    Export R2_ACCOUNT_ID, R2_BUCKET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY first.',
    'node evals/gates/backup/run.mjs --target r2 --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md',
    '#    If R2 rejects default AWS SDK checksums, retry with R2_DISABLE_CHECKSUM=1.',
    '',
    '# 3. Fallback: Live OVHcloud US Object Storage ($8.11/TB-month per §15, T0.3.9):',
    '#    Export OVH_S3_ENDPOINT, OVH_S3_REGION, OVH_S3_BUCKET, OVH_S3_ACCESS_KEY_ID, OVH_S3_SECRET_ACCESS_KEY first.',
    'node evals/gates/backup/run.mjs --target ovh --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md',
    '```',
    '',
  ];

  return lines.join('\n');
}
