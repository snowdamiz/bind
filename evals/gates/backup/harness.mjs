import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

import {
  PINNED_CLICKHOUSE_LINE,
  assertPinnedClickHouseVersion,
  assertPinnedClickHouseImage,
  assertPinnedMinioImage,
  assertLocalDockerEndpoint,
  redactSecrets,
  renderBackupSql,
  renderClickHouseServerConfigXml,
  renderClickHouseUsersConfigXml,
} from './config.mjs';
import { ensureBucket, listPrefixStats } from './s3-client.mjs';
import { createDockerResources } from './resources.mjs';
import { loopbackHttpRequest } from './loopback-http.mjs';

const execFileAsync = promisify(execFile);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCHEMA_SQL_PATH = path.join(HERE, 'schema.sql');

async function dockerCommand(args, { allowFail = false, env = process.env } = {}) {
  try {
    const { stdout, stderr } = await execFileAsync('docker', args, {
      maxBuffer: 16 * 1024 * 1024,
      timeout: 120_000,
      env,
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

// Resolve the effective endpoint without contacting a daemon, then bind every
// subsequent Docker command to that exact socket (including cleanup).
export async function localDocker(env = process.env, invoke = dockerCommand) {
  let endpoint;
  if (env.DOCKER_CONTEXT) {
    endpoint = (await invoke(['context', 'inspect', env.DOCKER_CONTEXT, '--format', '{{.Endpoints.docker.Host}}'], { env })).stdout;
  } else if (env.DOCKER_HOST) {
    endpoint = env.DOCKER_HOST;
  } else {
    const context = (await invoke(['context', 'show'], { env })).stdout;
    endpoint = (await invoke(['context', 'inspect', context, '--format', '{{.Endpoints.docker.Host}}'], { env })).stdout;
  }
  assertLocalDockerEndpoint(endpoint);
  const fixedEnv = { ...env };
  for (const key of ['DOCKER_CONTEXT', 'DOCKER_HOST', 'DOCKER_TLS', 'DOCKER_TLS_VERIFY', 'DOCKER_CERT_PATH']) {
    delete fixedEnv[key];
  }
  return (args, options = {}) => invoke(['--host', endpoint, ...args], { ...options, env: fixedEnv });
}

async function getPublishedPort(docker, containerId, containerPort) {
  const { stdout } = await docker(['port', containerId, `${containerPort}/tcp`]);
  const match = /^127\.0\.0\.1:(\d+)$/.exec(stdout);
  if (!match || Number(match[1]) < 1 || Number(match[1]) > 65535) {
    throw new Error(`Expected one IPv4 loopback published port for ${containerId}:${containerPort}.`);
  }
  return Number(match[1]);
}

async function waitForHttpOk(url, { timeoutMs = 60_000, intervalMs = 500, label = url } = {}) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (Date.now() < deadline) {
    try {
      const res = await loopbackHttpRequest(url, { signal: AbortSignal.timeout(3_000) });
      await res.text();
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
  const res = await loopbackHttpRequest(url, {
    method: 'POST',
    signal: AbortSignal.timeout(1_800_000),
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

// Stream every column in deterministic rec_seq order. TSV escapes embedded
// newlines, so a truncated response or appended HTTP query error also fails
// the independent row-line count. No giant result files or arrays are needed.
export async function hashOrderedRows(chunks) {
  const hash = crypto.createHash('sha256');
  let rows = 0;
  let bytes = 0;
  let lastByte = null;
  for await (const chunk of chunks) {
    const buffer = Buffer.from(chunk);
    hash.update(buffer);
    bytes += buffer.length;
    for (let i = buffer.indexOf(10); i !== -1; i = buffer.indexOf(10, i + 1)) rows++;
    if (buffer.length) lastByte = buffer[buffer.length - 1];
  }
  if (bytes && lastByte !== 10) throw new Error('Incomplete ordered TSV row stream.');
  return { sha256: hash.digest('hex'), rows, bytes };
}

async function openOrderedRows(baseUrl, sql, label) {
  const res = await loopbackHttpRequest(baseUrl, {
    method: 'POST',
    signal: AbortSignal.timeout(1_800_000),
    body: `${sql} FORMAT TabSeparated`,
  });
  if (!res.ok) {
    res.body.destroy();
    throw new Error(`Failed to read ordered ${label} (HTTP ${res.status}).`);
  }
  return res.body;
}

async function capturePayload(baseUrl, database, table) {
  return hashOrderedRows(await openOrderedRows(
    baseUrl, `SELECT * FROM ${database}.${table} ORDER BY rec_seq`, `${table} payload`,
  ));
}

// The physical rows of either MergeTree can change as parts merge. Read
// logical bucket keys and merged values, including event aggregate states.
export function rollupQuery(database, table) {
  const spec = {
    template_counts_1m: {
      key: 'project_id, env, service, template_id, event_id, severity',
      values: 'sum(record_count), sum(body_bytes)',
    },
    event_counts_1m: {
      key: 'project_id, event_id, env',
      values: 'sumMerge(event_count), uniqMerge(distinct_actors)',
    },
  }[table];
  if (!spec) throw new Error(`Unknown fixture rollup: ${table}`);
  return `SELECT toUnixTimestamp(minute) AS minute_epoch, ${spec.key}, ${spec.values}
    FROM ${database}.${table}
    GROUP BY minute, ${spec.key}
    ORDER BY minute_epoch, ${spec.key}`;
}

// Independent rollup oracle: enumerate every synthetic input, including the
// pre-delete event inputs in phase 2. Work one UTC minute at a time, merging
// overlapping phase/time cycles before sorting/emitting keys. Even at the
// multi-GB scale, memory is bounded by a single minute, not fixture size.
export function* expectedRollupRows(table, workload, phase, anchorEpochSec) {
  const template = table === 'template_counts_1m';
  if (!template && table !== 'event_counts_1m') throw new Error(`Unknown fixture rollup: ${table}`);
  const period = template ? 172800 : 604800;
  const base = template ? 'logs' : 'events';
  const phases = [{ start: anchorEpochSec, count: workload[`${base}Phase1`], sentinel: 'BindBackupSentinelAlpha ' }];
  if (phase === 2) phases.push({
    start: anchorEpochSec + 2 * 86400, count: workload[`${base}Phase2`], sentinel: 'BindBackupSentinelBeta ',
  });
  const lastSecond = Math.max(...phases.map(({ start, count }) => start + Math.min(count, period) - 1));
  const ordinaryBodyBytes = 'request completed status=200 project=1 '.length + workload.payloadBytes;
  for (let minute = Math.floor(anchorEpochSec / 60) * 60; minute <= lastSecond; minute += 60) {
    const groups = new Map();
    for (const { start, count, sentinel } of phases) {
      // n % period is the input's elapsed second. Enumerate all n mapping to
      // that second (a large fixture wraps the time period many times).
      const end = Math.min(period, count, minute + 60 - start);
      for (let second = Math.max(0, minute - start); second < end; second++) {
        for (let n = second; n < count; n += period) {
          const project = n % 5 + 1;
          const env = ['prod', 'staging', 'dev'][n % 3];
          const event = 2000 + n % 8;
          const key = (template
            ? [project, env, ['gateway', 'api', 'loader', 'worker'][n % 4], 1000 + n % 12, event, n % 17 === 0 ? 9 : project]
            : [project, event, env]).join('\t');
          let group = groups.get(key);
          if (!group) {
            group = { count: 0, bodyBytes: 0, actors: template ? null : new Set() };
            groups.set(key, group);
          }
          group.count++;
          if (template) group.bodyBytes += ordinaryBodyBytes + (n % 10 === 0 ? sentinel.length : 0);
          else group.actors.add(n % 500); // bijection with the seeded usr_N strings
        }
      }
    }
    // All non-time numeric key components have fixed decimal widths in this
    // fixture; ASCII string sorting is the same as SQL's typed key ordering.
    if (groups.size) yield [...groups.keys()].sort().map((key) => {
      const { count, bodyBytes, actors } = groups.get(key);
      return `${minute}\t${key}\t${count}\t${template ? bodyBytes : actors.size}\n`;
    }).join('');
  }
}

// Compare exact bytes regardless of HTTP chunk boundaries, not just hashes
// or aggregate totals. Keep both stream fingerprints as compact receipts.
export async function verifyOrderedRollupRows(actualChunks, expectedChunks, label) {
  const expectedIterator = expectedChunks[Symbol.iterator]();
  const expectedHash = crypto.createHash('sha256');
  let expectedBuffer = Buffer.alloc(0);
  let expectedOffset = 0;
  let expectedRows = 0;
  let expectedBytes = 0;
  let comparedBytes = 0;
  const advance = () => {
    for (let next = expectedIterator.next(); !next.done; next = expectedIterator.next()) {
      expectedBuffer = Buffer.from(next.value);
      expectedOffset = 0;
      if (!expectedBuffer.length) continue;
      expectedHash.update(expectedBuffer);
      expectedBytes += expectedBuffer.length;
      for (let i = expectedBuffer.indexOf(10); i !== -1; i = expectedBuffer.indexOf(10, i + 1)) expectedRows++;
      return true;
    }
    return false;
  };
  const checked = async function* () {
    for await (const chunk of actualChunks) {
      const actual = Buffer.from(chunk);
      let offset = 0;
      while (offset < actual.length) {
        if (expectedOffset === expectedBuffer.length && !advance()) {
          throw new Error(`${label}: unexpected logical bucket content after byte ${comparedBytes}`);
        }
        const length = Math.min(actual.length - offset, expectedBuffer.length - expectedOffset);
        if (!actual.subarray(offset, offset + length).equals(expectedBuffer.subarray(expectedOffset, expectedOffset + length))) {
          let mismatch = 0;
          while (actual[offset + mismatch] === expectedBuffer[expectedOffset + mismatch]) mismatch++;
          throw new Error(`${label}: logical bucket key or merged value mismatch in stream at byte ${comparedBytes + mismatch}`);
        }
        offset += length;
        expectedOffset += length;
        comparedBytes += length;
      }
      yield actual;
    }
    if (expectedOffset !== expectedBuffer.length || advance()) {
      throw new Error(`${label}: missing logical bucket content after byte ${comparedBytes}`);
    }
  };
  const buckets = await hashOrderedRows(checked());
  const expectedBuckets = { sha256: expectedHash.digest('hex'), rows: expectedRows, bytes: expectedBytes };
  return { buckets, expected_buckets: expectedBuckets };
}

async function captureRollup(baseUrl, database, table, workload, phase, anchorEpochSec) {
  return verifyOrderedRollupRows(
    await openOrderedRows(baseUrl, rollupQuery(database, table), `${table} logical buckets`),
    expectedRollupRows(table, workload, phase, anchorEpochSec),
    `${database}.${table} phase ${phase}`,
  );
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

function buildPayloadExpr(payloadBytes, number = "number") {
  // Deterministic high-entropy hex string of exact length `payloadBytes`,
  // constructed from sipHash128 so ZSTD does not collapse parts to trivial size.
  const blocks = Math.max(1, Math.ceil(payloadBytes / 32));
  const parts = [];
  for (let b = 0; b < blocks; b += 1) {
    parts.push(`hex(sipHash128(toUInt64(${number}), toUInt64(${b + 1}), toUInt64(9001)))`);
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

async function captureDatabaseSnapshot(baseUrl, database, workload, phase, anchorEpochSec) {
  // rec_seq is globally unique in this synthetic fixture, with each phase
  // occupying a contiguous range before DELETE. Reconstruct numbers() input
  // from identities rather than trusting source counts or restored counts.
  const membership = (table) => {
    const first = workload[`${table}Phase1`];
    const last = first + (phase === 2 ? workload[`${table}Phase2`] : 0);
    const n = `if(rec_seq <= ${first}, rec_seq - 1, rec_seq - ${first} - 1)`;
    const invalid = [
      `rec_seq < 1 OR rec_seq > ${last}`,
      `parser_version != if(rec_seq <= ${first}, 1, 2)`,
      `project_id != ((${n}) % 5) + 1`,
    ];
    if (table === 'events' && phase === 2) invalid.push(`((${n}) % 115) = 92`);
    return `toUInt64(uniqExact(rec_seq)) AS distinct_rec_seq,
        toUInt64(countIf(${invalid.join(' OR ')})) AS invalid_identity_count`;
  };
  const logN = `if(rec_seq <= ${workload.logsPhase1}, rec_seq - 1, rec_seq - ${workload.logsPhase1} - 1)`;
  const expectedBody = `concat(
      'request completed status=', toString(200 + (${logN}) % 5 * 100),
      ' project=', toString((${logN}) % 5 + 1),
      if((${logN}) % 10 = 0,
         if(rec_seq <= ${workload.logsPhase1}, ' BindBackupSentinelAlpha ', ' BindBackupSentinelBeta '), ' '),
      ${buildPayloadExpr(workload.payloadBytes, logN)}
    )`;

  const tables = await chQuery(
    baseUrl,
    `SELECT name, engine FROM system.tables WHERE database = '${database}' ORDER BY name`,
    { format: 'JSONEachRow' },
  );

  const [logsSummary] = await chQuery(
    baseUrl,
    `SELECT
        toUInt64(count()) AS row_count,
        ${membership('logs')},
        toUInt64(countIf(body != ${expectedBody})) AS payload_mismatch_count,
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
        ${membership('events')},
        toUInt64(countIf(project_id = 3 AND severity = 9)) AS delete_predicate_count,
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
    logs: { ...logsSummary, by_project: logsByProject, payload: await capturePayload(baseUrl, database, 'logs') },
    events: { ...eventsSummary, by_project: eventsByProject, payload: await capturePayload(baseUrl, database, 'events') },
    template_counts_1m: {
      ...templateRollup, by_project: templateRollupByProject,
      ...await captureRollup(baseUrl, database, 'template_counts_1m', workload, phase, anchorEpochSec),
    },
    event_counts_1m: {
      ...eventRollup, by_project: eventRollupByProject,
      ...await captureRollup(baseUrl, database, 'event_counts_1m', workload, phase, anchorEpochSec),
    },
    parts: partsStats,
  };
}

// Independent arithmetic oracle for the generator and deletion predicate.
// n % 5 = 2 and n % 23 = 0 iff n % 115 = 92.
export function expectedDeletedRows(count) {
  return count <= 92 ? 0 : 1 + Math.floor((count - 93) / 115);
}

export function expectedFixture(workload, phase) {
  const logs = workload.logsPhase1 + (phase === 2 ? workload.logsPhase2 : 0);
  const eventsBeforeDelete = workload.eventsPhase1 + (phase === 2 ? workload.eventsPhase2 : 0);
  const deletedPhase1 = expectedDeletedRows(workload.eventsPhase1);
  const deletedPhase2 = phase === 2 ? expectedDeletedRows(workload.eventsPhase2) : 0;
  const deleted = phase === 2 ? deletedPhase1 + deletedPhase2 : 0;
  const alpha = Math.ceil(workload.logsPhase1 / 10);
  const beta = phase === 2 ? Math.ceil(workload.logsPhase2 / 10) : 0;
  // The sentinel replaces one space; each ordinary body has the same
  // prefix length because the synthetic status and project are fixed width.
  const bodyBytes = (BigInt(logs) * BigInt('request completed status=200 project=1 '.length + workload.payloadBytes))
      + BigInt(alpha) * BigInt('BindBackupSentinelAlpha '.length)
      + BigInt(beta) * BigInt('BindBackupSentinelBeta '.length);
  return {
    logs, events: eventsBeforeDelete - deleted, deleted,
    deletePredicateCount: phase === 1 ? deletedPhase1 : 0,
    eventsBeforeDelete, alpha, beta, bodyBytes: bodyBytes.toString(),
    distinctActors: Math.min(500, Math.max(workload.eventsPhase1, phase === 2 ? workload.eventsPhase2 : 0)),
  };
}

export function compareFixture(snapshot, workload, phase, label) {
  const expected = expectedFixture(workload, phase);
  const diffs = [];
  const eq = (field, actual, wanted) => {
    if (String(actual) !== String(wanted)) diffs.push(`${label}.${field}: expected ${wanted}, got ${actual}`);
  };
  eq('tables', JSON.stringify(snapshot.tables), JSON.stringify([
    { name: 'event_counts_1m', engine: 'AggregatingMergeTree' },
    { name: 'events', engine: 'MergeTree' },
    { name: 'logs', engine: 'MergeTree' },
    { name: 'template_counts_1m', engine: 'SummingMergeTree' },
    { name: 'template_counts_1m_mv', engine: 'MaterializedView' },
  ]));
  for (const table of ['logs', 'events']) {
    const value = snapshot[table];
    eq(`${table}.row_count`, value.row_count, expected[table]);
    eq(`${table}.distinct_rec_seq`, value.distinct_rec_seq, expected[table]);
    eq(`${table}.invalid_identity_count`, value.invalid_identity_count, 0);
    eq(`${table}.payload.rows`, value.payload?.rows, expected[table]);
    if (!/^[a-f0-9]{64}$/.test(value.payload?.sha256 ?? '') || !(value.payload?.bytes > 0)) {
      diffs.push(`${label}.${table}: missing ordered payload evidence`);
    }
  }
  eq('logs.payload_mismatch_count', snapshot.logs.payload_mismatch_count, 0);
  eq('logs.total_body_bytes', snapshot.logs.total_body_bytes, expected.bodyBytes);
  eq('logs.alpha_token_hits', snapshot.logs.alpha_token_hits, expected.alpha);
  eq('logs.beta_token_hits', snapshot.logs.beta_token_hits, expected.beta);
  eq('events.delete_predicate_count', snapshot.events.delete_predicate_count, expected.deletePredicateCount);
  eq('template_counts_1m.total_record_count', snapshot.template_counts_1m.total_record_count, expected.logs);
  eq('template_counts_1m.total_body_bytes', snapshot.template_counts_1m.total_body_bytes, expected.bodyBytes);
  // This historical fixture holds the pre-delete aggregate states; it is
  // deliberately not a qualification of the current dirty-rollup protocol.
  eq('event_counts_1m.total_event_count', snapshot.event_counts_1m.total_event_count, expected.eventsBeforeDelete);
  eq('event_counts_1m.distinct_actors', snapshot.event_counts_1m.distinct_actors, expected.distinctActors);
  for (const [table, maxRows] of [
    ['template_counts_1m', expected.logs],
    ['event_counts_1m', expected.eventsBeforeDelete],
  ]) {
    const { buckets, expected_buckets: oracle } = snapshot[table];
    for (const evidence of [buckets, oracle]) {
      if (!/^[a-f0-9]{64}$/.test(evidence?.sha256 ?? '') ||
          !Number.isSafeInteger(evidence?.rows) || evidence.rows <= 0 || evidence.rows > maxRows ||
          !Number.isSafeInteger(evidence?.bytes) || evidence.bytes <= 0) {
        diffs.push(`${label}.${table}: missing or invalid logical bucket evidence`);
      }
    }
    eq(`${table}.buckets`, JSON.stringify(buckets), JSON.stringify(oracle));
  }
  return { ok: diffs.length === 0, diffs, expected };
}

export function compareSnapshots(expected, actual, label) {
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
  checkEq('logs.distinct_rec_seq', expected.logs.distinct_rec_seq, actual.logs.distinct_rec_seq);
  checkEq('logs.invalid_identity_count', expected.logs.invalid_identity_count, actual.logs.invalid_identity_count);
  checkEq('logs.payload', expected.logs.payload, actual.logs.payload);
  checkEq('logs.min_rec_seq', expected.logs.min_rec_seq, actual.logs.min_rec_seq);
  checkEq('logs.max_rec_seq', expected.logs.max_rec_seq, actual.logs.max_rec_seq);
  checkEq('logs.payload_mismatch_count', expected.logs.payload_mismatch_count, actual.logs.payload_mismatch_count);
  checkEq('logs.total_body_bytes', expected.logs.total_body_bytes, actual.logs.total_body_bytes);
  checkEq('logs.content_hash', expected.logs.content_hash, actual.logs.content_hash);
  checkEq('logs.alpha_token_hits', expected.logs.alpha_token_hits, actual.logs.alpha_token_hits);
  checkEq('logs.beta_token_hits', expected.logs.beta_token_hits, actual.logs.beta_token_hits);
  checkEq('logs.by_project', expected.logs.by_project, actual.logs.by_project);

  checkEq('events.row_count', expected.events.row_count, actual.events.row_count);
  checkEq('events.distinct_rec_seq', expected.events.distinct_rec_seq, actual.events.distinct_rec_seq);
  checkEq('events.invalid_identity_count', expected.events.invalid_identity_count, actual.events.invalid_identity_count);
  checkEq('events.payload', expected.events.payload, actual.events.payload);
  checkEq('events.delete_predicate_count', expected.events.delete_predicate_count, actual.events.delete_predicate_count);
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

  for (const table of ['template_counts_1m', 'event_counts_1m']) {
    checkEq(`${table}.buckets`, expected[table].buckets, actual[table].buckets);
    checkEq(`${table}.expected_buckets`, expected[table].expected_buckets, actual[table].expected_buckets);
  }
  return { ok: diffs.length === 0, diffs };
}

export async function collectMachineInfo(docker) {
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

export async function collectProvenance() {
  const git = async (...args) => (await execFileAsync('git', ['-C', HERE, ...args], { timeout: 10_000 })).stdout.trim();
  const bindRevision = await git('rev-parse', 'HEAD');
  const meshGitlink = await git('rev-parse', `${bindRevision}:vendor/mesh`);
  const files = ['config.mjs', 'harness.mjs', 'run.mjs', 's3-client.mjs', 'resources.mjs', 'loopback-http.mjs', 'schema.sql', 'test.mjs'];
  const sourceSha256 = Object.fromEntries(await Promise.all(files.map(async (name) => [
    name,
    crypto.createHash('sha256').update(await fs.readFile(path.join(HERE, name))).digest('hex'),
  ])));
  return { bindRevision, meshGitlink, meshExecuted: false, sourceSha256 };
}

export function formatBytes(bytes) {
  const n = Number(bytes || 0);
  if (n < 1024) return `${n} B`;
  if (n < 1024 ** 2) return `${(n / 1024).toFixed(2)} KiB`;
  if (n < 1024 ** 3) return `${(n / 1024 ** 2).toFixed(2)} MiB`;
  return `${(n / 1024 ** 3).toFixed(2)} GiB`;
}

// Preserve both errors if failure handling itself fails; never let cleanup
// replace the original observation or leak the gate's credential values.
export async function failWithCleanup(err, cleanup, secretValues, log) {
  const original = redactSecrets(err.message, secretValues);
  log(`[backup-gate] Failure: ${original}`);
  try {
    await cleanup();
  } catch (cleanupErr) {
    if (cleanupErr !== err) {
      throw new Error(`${original}\nCleanup failed: ${redactSecrets(cleanupErr.message, secretValues)}`);
    }
  }
  throw new Error(original);
}

export async function runBackupGate({
  runId,
  database,
  clickhouseImage,
  minioImage,
  workload,
  targetConfig,
  commandDisplay,
  allowLocalRun = false,
  allowRemoteWrite = false,
  keepOnFail = false,
  log = (msg) => console.error(msg),
}) {
  if (!allowLocalRun) throw new Error('Refusing to execute Docker without --allow-local-run.');
  if (targetConfig.isRemote && !allowRemoteWrite) throw new Error('Refusing remote writes without --allow-remote-write.');
  assertPinnedClickHouseImage(clickhouseImage);
  assertPinnedMinioImage(minioImage);
  const startedAt = new Date();
  const safeRunTag = runId.toLowerCase().replace(/[^a-z0-9-]/g, '');
  const networkName = `bind-backup-net-${safeRunTag}`;
  const minioContainer = `bind-backup-minio-${safeRunTag}`;
  const sourceContainer = `bind-backup-ch-src-${safeRunTag}`;
  const fullTargetContainer = `bind-backup-ch-full-${safeRunTag}`;
  const incrementalTargetContainer = `bind-backup-ch-incr-${safeRunTag}`;

  if (targetConfig.target === 'minio') {
    const endpoint = `http://${minioContainer}:9000`;
    if (targetConfig.isRemote || targetConfig.endpoint !== endpoint ||
        targetConfig.bucket !== 'backups' || targetConfig.prefix !== `backup-gate/${runId}` ||
        targetConfig.fullUrl !== `${endpoint}/backups/${targetConfig.prefix}/full` ||
        targetConfig.incrementalUrl !== `${endpoint}/backups/${targetConfig.prefix}/incremental`) {
      throw new Error('Local target must address only this run’s disposable MinIO.');
    }
  }
  const expectedPhase2 = expectedFixture(workload, 2);
  if (expectedDeletedRows(workload.eventsPhase1) === 0 || expectedPhase2.deleted === 0) {
    throw new Error('Fixture must exercise a non-empty delete from the full backup baseline.');
  }

  // No mutation (including cleanup) may happen until the local socket and
  // exact cached images have been checked. Never pull images during a gate.
  const docker = await localDocker();
  const provenance = await collectProvenance();
  const machine = await collectMachineInfo(docker);
  const cachedImageId = async (image) => {
    const { stdout } = await docker(['image', 'inspect', '--format', '{{.Id}}', image]);
    if (!/^sha256:[a-f0-9]{64}$/.test(stdout)) throw new Error('Missing exact cached image ID.');
    return stdout;
  };
  const clickhouseImageId = await cachedImageId(clickhouseImage);
  const minioImageId = targetConfig.target === 'minio' ? await cachedImageId(minioImage) : null;

  const secretValues = [targetConfig.accessKeyId, targetConfig.secretAccessKey];
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), `bind-backup-gate-${safeRunTag}-`));
  await fs.chmod(tempDir, 0o700);
  const serverXmlPath = path.join(tempDir, 'bind_backup_s3.xml');
  const usersXmlPath = path.join(tempDir, 'bind_backup_settings.xml');

  const resources = createDockerResources(docker, runId, log);
  let succeeded = false;
  let interrupted = false;
  let cleanupPromise;
  const cleanup = () => {
    if (!cleanupPromise) cleanupPromise = (async () => {
      const retain = !succeeded && keepOnFail;
      try {
        await resources.close({ retain });
        if (retain) {
          log(`[backup-gate] --keep-on-fail active; retaining run containers and ${tempDir}`);
        } else {
          await fs.rm(tempDir, { recursive: true, force: true });
        }
      } catch (err) {
        log(`[backup-gate] Cleanup unconfirmed; retaining failure evidence at ${tempDir} (restricted configuration, may contain credentials).`);
        throw err;
      }
    })();
    return cleanupPromise;
  };

  const onSignal = async () => {
    interrupted = true;
    succeeded = false;
    log('[backup-gate] Interrupted; waiting for in-flight resource operations before cleanup...');
    try { await cleanup(); }
    catch (err) { log(`[backup-gate] Cleanup failed: ${redactSecrets(err.message, secretValues)}`); }
    process.exit(130);
  };
  process.once('SIGINT', onSignal);
  process.once('SIGTERM', onSignal);

  try {
    const serverXml = renderClickHouseServerConfigXml(targetConfig, { redact: false });
    const usersXml = renderClickHouseUsersConfigXml(targetConfig);
    await fs.writeFile(serverXmlPath, serverXml, { mode: 0o644 });
    await fs.writeFile(usersXmlPath, usersXml, { mode: 0o644 });

    log(`[backup-gate] Run ID: ${runId}`);
    log(`[backup-gate] UTC start: ${startedAt.toISOString()}`);
    log(`[backup-gate] Command: ${redactSecrets(commandDisplay, secretValues)}`);
    log(`[backup-gate] Provenance: ${JSON.stringify(provenance)}`);
    log(`[backup-gate] Machine: ${JSON.stringify(machine)}`);
    log(`[backup-gate] Cached image IDs: ${JSON.stringify({ clickhouseImage, clickhouseImageId, minioImageId })}`);
    log(`[backup-gate] Target: ${targetConfig.providerLabel} (${targetConfig.endpointDisplay}/${targetConfig.bucket}/${targetConfig.prefix})`);
    log(`[backup-gate] Creating isolated Docker network ${networkName}...`);
    const networkId = await resources.createNetwork(networkName);

    let hostS3Endpoint = targetConfig.endpoint;
    if (targetConfig.target === 'minio') {
      log(`[backup-gate] Starting disposable MinIO (${minioImage})...`);
      const minioId = await resources.createContainer(minioContainer, networkId, minioImageId, [
        '-p',
        '127.0.0.1::9000',
        '-e',
        `MINIO_ROOT_USER=${targetConfig.accessKeyId}`,
        '-e',
        `MINIO_ROOT_PASSWORD=${targetConfig.secretAccessKey}`,
        '-e', 'MINIO_UPDATE=off',
        '-e', 'NO_PROXY=*',
        '-e', 'no_proxy=*',
        minioImageId,
        'server',
        '/data',
      ]);
      const minioPort = await getPublishedPort(docker, minioId, 9000);
      hostS3Endpoint = `http://127.0.0.1:${minioPort}`;
      await waitForHttpOk(`${hostS3Endpoint}/minio/health/ready`, {
        timeoutMs: 45_000,
        label: 'MinIO /minio/health/ready',
      });
      await ensureBucket({
        localOnly: true,
        endpoint: hostS3Endpoint,
        region: targetConfig.region,
        bucket: targetConfig.bucket,
        accessKeyId: targetConfig.accessKeyId,
        secretAccessKey: targetConfig.secretAccessKey,
      });
      log(`[backup-gate] MinIO ready at ${hostS3Endpoint}; bucket "${targetConfig.bucket}" ensured.`);
    }

    const startClickHouse = async (containerName) => {
      const id = await resources.createContainer(containerName, networkId, clickhouseImageId, [
        '-p',
        '127.0.0.1::8123',
        '-e',
        'CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1',
        ...(targetConfig.target === 'minio' ? ['-e', 'NO_PROXY=*', '-e', 'no_proxy=*'] : []),
        '-v',
        `${serverXmlPath}:/etc/clickhouse-server/config.d/bind_backup_s3.xml:ro`,
        '-v',
        `${usersXmlPath}:/etc/clickhouse-server/users.d/zz_bind_backup_settings.xml:ro`,
        clickhouseImageId,
      ]);
      const httpPort = await getPublishedPort(docker, id, 8123);
      const url = `http://127.0.0.1:${httpPort}`;
      await waitForHttpOk(`${url}/ping`, { timeoutMs: 60_000, label: `${containerName} /ping` });
      return { id, url };
    };

    log(`[backup-gate] Starting source ClickHouse node (${clickhouseImage})...`);
    const { id: sourceId, url: sourceUrl } = await startClickHouse(sourceContainer);
    const sourceVersion = assertPinnedClickHouseVersion(await chQuery(sourceUrl, 'SELECT version()'));
    const verifyEmptyNode = async (url) => {
      // Count all user tables, not just the chosen restore database.
      const tables = Number(await chQuery(url,
        "SELECT count() FROM system.tables WHERE database NOT IN ('system', 'information_schema', 'INFORMATION_SCHEMA')"));
      if (tables !== 0) throw new Error(`Expected fresh restore node with zero user tables; found ${tables}.`);
      return tables;
    };
    const prefixStats = (prefix) => listPrefixStats({
      localOnly: targetConfig.target === 'minio',
      endpoint: hostS3Endpoint, region: targetConfig.region, bucket: targetConfig.bucket,
      prefix, accessKeyId: targetConfig.accessKeyId, secretAccessKey: targetConfig.secretAccessKey,
    });
    const beforeBackup = await prefixStats(`${targetConfig.prefix}/`);
    if (beforeBackup.objectCount !== 0) throw new Error('Run-specific backup prefix is not empty.');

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
    const phase1Source = await captureDatabaseSnapshot(sourceUrl, database, workload, 1, anchorEpochSec);
    const phase1Fixture = compareFixture(phase1Source, workload, 1, 'phase1_source');
    if (!phase1Fixture.ok) throw new Error(phase1Fixture.diffs.join('\n'));

    const sqlOps = renderBackupSql(database);

    // Full backup to S3.
    log(`[backup-gate] Running FULL backup: ${sqlOps.fullBackup}`);
    const fullBackup = await runAsyncBackupOrRestore(sourceUrl, sqlOps.fullBackup, 'BACKUP_CREATED');
    const fullS3Stats = await prefixStats(`${targetConfig.prefix}/full/`);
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
    if (deletedCandidates !== expectedPhase2.deleted) {
      throw new Error(`Delete candidates ${deletedCandidates} != independently expected ${expectedPhase2.deleted}.`);
    }
    await chQuery(
      sourceUrl,
      `DELETE FROM ${database}.events WHERE project_id = 3 AND severity = 9`,
      { params: { lightweight_deletes_sync: 2 } },
    );
    const seed2Ms = Date.now() - seed2Start;
    const phase2Source = await captureDatabaseSnapshot(sourceUrl, database, workload, 2, anchorEpochSec);
    const phase2Fixture = compareFixture(phase2Source, workload, 2, 'phase2_source');
    if (!phase2Fixture.ok) throw new Error(phase2Fixture.diffs.join('\n'));

    // Incremental backup to S3 using base_backup.
    log(`[backup-gate] Running INCREMENTAL backup: ${sqlOps.incrementalBackup}`);
    const incrBackup = await runAsyncBackupOrRestore(
      sourceUrl,
      sqlOps.incrementalBackup,
      'BACKUP_CREATED',
    );
    const incrS3Stats = await prefixStats(`${targetConfig.prefix}/incremental/`);
    log(
      `[backup-gate] Incremental backup created in ${incrBackup.durationMs}ms (S3 objects=${incrS3Stats.objectCount}, S3 bytes=${formatBytes(incrS3Stats.totalBytes)}).`,
    );

    if (fullS3Stats.objectCount <= 0 || fullS3Stats.totalBytes <= 0 ||
        incrS3Stats.objectCount <= 0 || incrS3Stats.totalBytes <= 0) {
      throw new Error('Expected nonempty full and incremental S3 backup objects.');
    }
    // Destroy the source before restoring. Restore each chain into a separate,
    // newly created node with no prior data or tables.
    await resources.removeContainer(sourceId);
    const { id: fullTargetId, url: fullTargetUrl } = await startClickHouse(fullTargetContainer);
    const fullTargetVersion = assertPinnedClickHouseVersion(await chQuery(fullTargetUrl, 'SELECT version()'));
    const fullTargetInitialTables = await verifyEmptyNode(fullTargetUrl);
    log(`[backup-gate] Restoring FULL backup into fresh node: ${sqlOps.restoreFull}`);
    const fullRestore = await runAsyncBackupOrRestore(fullTargetUrl, sqlOps.restoreFull, 'RESTORED');
    const fullRestoredSnapshot = await captureDatabaseSnapshot(fullTargetUrl, `${database}_full`, workload, 1, anchorEpochSec);
    const fullFixture = compareFixture(fullRestoredSnapshot, workload, 1, 'full_restore');
    const fullComparison = compareSnapshots(phase1Source, fullRestoredSnapshot, 'full_restore');
    if (!fullFixture.ok || !fullComparison.ok) {
      throw new Error([...fullFixture.diffs, ...fullComparison.diffs].join('\n'));
    }
    await resources.removeContainer(fullTargetId);

    const { url: incrementalTargetUrl } = await startClickHouse(incrementalTargetContainer);
    const incrementalTargetVersion = assertPinnedClickHouseVersion(await chQuery(incrementalTargetUrl, 'SELECT version()'));
    const incrementalTargetInitialTables = await verifyEmptyNode(incrementalTargetUrl);
    log(`[backup-gate] Restoring incremental chain into separate fresh node: ${sqlOps.restoreIncremental}`);
    const incrRestore = await runAsyncBackupOrRestore(incrementalTargetUrl, sqlOps.restoreIncremental, 'RESTORED');
    const incrRestoredSnapshot = await captureDatabaseSnapshot(incrementalTargetUrl, database, workload, 2, anchorEpochSec);
    const incrFixture = compareFixture(incrRestoredSnapshot, workload, 2, 'incremental_restore');
    const incrComparison = compareSnapshots(phase2Source, incrRestoredSnapshot, 'incremental_restore');

    const multipartExercised = fullBackup.s3Profile.s3CreateMultipartUpload > 0 &&
        fullBackup.s3Profile.s3UploadPart > 0;
    // A successful compatibility experiment (including MinIO, custom S3,
    // a smoke run, or a non-US experiment) does NOT close T0.3.9.
    const liveQualification = {
      multiGbFullLogs: workload.scale === 'multi-gb' &&
        BigInt(phase1Source.logs.total_body_bytes) >= 2_000_000_000n,
      multipartExercised,
      plannedEndpoint: targetConfig.target === 'r2'
        ? /^https:\/\/[a-z0-9-]+\.us\.r2\.cloudflarestorage\.com$/i.test(targetConfig.endpoint)
        : targetConfig.target === 'ovh' &&
          /^https:\/\/s3\.us-[a-z0-9-]+\.io\.cloud\.ovh\.us$/i.test(targetConfig.endpoint) &&
          /^us-/i.test(targetConfig.region),
    };
    const liveQualified = Object.values(liveQualification).every(Boolean);
    const allChecksPassed = fullComparison.ok && incrComparison.ok && fullFixture.ok && incrFixture.ok;
    if (!allChecksPassed) {
      throw new Error(`Verification mismatch:\n${[...incrFixture.diffs, ...incrComparison.diffs].join('\n')}`);
    }
    if (JSON.stringify(await collectProvenance()) !== JSON.stringify(provenance)) {
      throw new Error('Gate source or Git provenance changed during execution.');
    }

    if (interrupted) throw new Error('Backup gate interrupted.');
    succeeded = true;

    const result = {
      gate: 'T0.3.9',
      name: 'backup',
      runId,
      timestampUtc: startedAt.toISOString(),
      completedAtUtc: new Date().toISOString(),
      command: redactSecrets(commandDisplay, secretValues),
      machine,
      provenance,
      ...resources.evidence(),
      clickhouse: {
        pinnedLine: PINNED_CLICKHOUSE_LINE,
        image: clickhouseImage,
        sourceVersion,
        imageId: clickhouseImageId,
        targetVersion: fullTargetVersion,
        incrementalTargetVersion,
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
        minioImageId,
      },
      workload,
      fixtureAnchorEpochSec: anchorEpochSec,
      liveQualification,
      checks: {
        targetStartedEmpty: fullTargetInitialTables === 0 && incrementalTargetInitialTables === 0,
        fullTargetInitialTables,
        incrementalTargetInitialTables,
        phase1Fixture,
        phase2Fixture,
        fullFixture,
        incrFixture,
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
          id: fullBackup.id,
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
          id: incrBackup.id,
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
          id: fullRestore.id,
          status: fullRestore.status,
          filesRead: Number(fullRestore.files_read || 0),
          bytesRead: Number(fullRestore.bytes_read || 0),
          s3Profile: fullRestore.s3Profile,
        },
        incremental: {
          id: incrRestore.id,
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
      verdict: computeVerdict(targetConfig.target, allChecksPassed, liveQualified),
    };

    await cleanup();
    if (interrupted) throw new Error('Backup gate interrupted.');
    result.completedAtUtc = new Date().toISOString();
    result.timingsMs.total = Date.now() - startedAt.getTime();
    result.checks.cleanupConfirmed = true;
    return result;
  } catch (err) {
    await failWithCleanup(err, cleanup, secretValues, log);
  } finally {
    process.removeListener('SIGINT', onSignal);
    process.removeListener('SIGTERM', onSignal);
  }
}

export function computeVerdict(targetId, passed, liveQualified = false) {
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
        'LOCAL PASS (disposable MinIO) / LIVE GATE PENDING (Cloudflare R2 `us` jurisdiction not tested in this run)',
    };
  }
  if (!liveQualified || !['r2', 'ovh'].includes(targetId)) {
    return {
      localExecutionStatus: 'PASS',
      overallGateStatus: 'PENDING_LIVE_ENDPOINT',
      summaryLine: `COMPATIBILITY PASS (${targetId}) / LIVE GATE NOT QUALIFIED (requires planned endpoint and multi-GB run)`,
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
}

export function renderMarkdownReport(result, { jsonSha256 = null } = {}) {
  const p1 = result.snapshots.phase1Source;
  const rFull = result.snapshots.fullRestored;
  const p2 = result.snapshots.phase2Source;
  const rIncr = result.snapshots.incrementalRestored;

  const isLocalOnly = result.target.id === 'minio';
  const r2StatusRow =
    result.target.id === 'r2'
      ? `**${result.verdict.overallGateStatus}**`
      : '**NOT RUN in this invocation**';
  const ovhStatusRow =
    result.target.id === 'ovh'
      ? `**${result.verdict.overallGateStatus}**`
      : '**NOT RUN in this invocation (fallback only if R2 fails)**';

  const lines = [
    '# Backup Gate Report (T0.3.9)',
    '',
    `- **Verdict:** ${result.verdict.summaryLine}`,
    `- **Plan references:** \`docs/plan/15-reliability-operations.md\` (§15 Backups, restore drills and recovery objectives) and \`docs/plan/21-task-breakdown.md\` (§21 T0.3.9 Backup gate)`,
    `- **Run ID:** \`${result.runId}\``,
    `- **Timestamp (UTC):** ${result.timestampUtc} — ${result.completedAtUtc}`,
    `- **Bind revision:** \`${result.provenance.bindRevision}\``,
    `- **Recorded Mesh gitlink (not executed by this gate):** \`${result.provenance.meshGitlink}\``,
    ...(jsonSha256 ? [`- **Complete JSON receipt SHA-256:** \`${jsonSha256}\``] : []),
    `- **Command:** \`${result.command}\``,
    '',
    '## Exact gate input SHA-256',
    '',
    ...Object.entries(result.provenance.sourceSha256).map(([file, sha]) => `- \`${file}\`: \`${sha}\``),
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
    `| ClickHouse source / full target / incremental target version | \`${result.clickhouse.sourceVersion}\` / \`${result.clickhouse.targetVersion}\` / \`${result.clickhouse.incrementalTargetVersion}\` |`,
    `| ClickHouse Docker image ID | \`${result.clickhouse.imageId}\` |`,
    `| S3 target | ${result.target.providerLabel} (\`${result.target.endpoint}/${result.target.bucket}/${result.target.prefix}\`, region \`${result.target.region}\`) |`,
    ...(result.target.minioImage ? [`| MinIO pinned image | \`${result.target.minioImage}\` (image ID \`${result.target.minioImageId}\`) |`] : []),
    `| S3 backup settings | \`allow_s3_native_copy=${result.target.allowS3NativeCopy}\`, \`s3_strict_upload_part_size=${result.target.strictUploadPartSize}\`, \`s3_max_single_part_upload_size=${result.target.maxSinglePartUploadSize}\`, \`s3_disable_checksum=${result.target.disableChecksum ? 1 : 0}\`, \`s3_check_objects_after_upload=${result.target.checkObjectsAfterUpload ? 1 : 0}\` |`,
    '',
    '## Disposable resource witnesses',
    '',
    `- Network \`${result.networkEvidence.name}\`: ID \`${result.networkEvidence.networkId}\`, labels \`${JSON.stringify(result.networkEvidence.labels)}\``,
    ...Object.entries(result.containerEvidence).map(([name, witness]) =>
      `- \`${name}\`: container \`${witness.containerId}\`, image \`${witness.imageId}\`, labels \`${JSON.stringify(witness.labels)}\``),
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
    '### 3. Independent fixture and exact ordered payload witnesses',
    '',
    '| Snapshot | Table | Expected rows | Actual rows | Distinct rec_seq | Invalid identities | Ordered TSV rows / bytes | Ordered TSV SHA-256 |',
    '| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |',
    ...[
      ['Phase 1 source', p1, result.checks.phase1Fixture.expected],
      ['Full restore', rFull, result.checks.fullFixture.expected],
      ['Phase 2 source', p2, result.checks.phase2Fixture.expected],
      ['Incremental restore', rIncr, result.checks.incrFixture.expected],
    ].flatMap(([label, snapshot, expected]) => ['logs', 'events'].map((table) => {
      const row = snapshot[table];
      return `| ${label} | ${table} | ${expected[table]} | ${row.row_count} | ${row.distinct_rec_seq} | ${row.invalid_identity_count} | ${row.payload.rows} / ${row.payload.bytes} | \`${row.payload.sha256}\` |`;
    })),
    '',
    '### Logical rollup buckets (complete key, merged values, exact stream comparison)',
    '',
    `- Synthetic fixture anchor (UTC epoch seconds): ${result.fixtureAnchorEpochSec}.`,
    '',
    '| Snapshot | Rollup | Actual / expected buckets | Actual / expected TSV bytes | Actual / expected SHA-256 |',
    '| --- | --- | ---: | ---: | --- |',
    ...[
      ['Phase 1 source', p1], ['Full restore', rFull],
      ['Phase 2 source', p2], ['Incremental restore', rIncr],
    ].flatMap(([label, snapshot]) => ['template_counts_1m', 'event_counts_1m'].map((table) => {
      const { buckets, expected_buckets: oracle } = snapshot[table];
      return `| ${label} | ${table} | ${buckets.rows} / ${oracle.rows} | ${buckets.bytes} / ${oracle.bytes} | \`${buckets.sha256}\` / \`${oracle.sha256}\` |`;
    })),
    '',
    `- Live qualification predicates (all required): ${JSON.stringify(result.liveQualification)}.`,
    `- Independent phase-1 / phase-2 log body bytes: ${result.checks.phase1Fixture.expected.bodyBytes} / ${result.checks.phase2Fixture.expected.bodyBytes}. Body mismatches: ${p1.logs.payload_mismatch_count} / ${rFull.logs.payload_mismatch_count} / ${p2.logs.payload_mismatch_count} / ${rIncr.logs.payload_mismatch_count} (source/restore in each phase; all must be zero).`,
    `- Independently expected deleted identities: ${result.checks.phase2Fixture.expected.deleted}; post-delete matching rows: ${p2.events.delete_predicate_count} source / ${rIncr.events.delete_predicate_count} restore (both zero).`,
    `- Separate restored nodes had ${result.checks.fullTargetInitialTables} / ${result.checks.incrementalTargetInitialTables} user tables before RESTORE; source removed before restore; cleanup confirmed: ${result.checks.cleanupConfirmed}.`,
    `- Backup operation IDs: \`${result.backups.full.id}\` / \`${result.backups.incremental.id}\`. Restore operation IDs: \`${result.restores.full.id}\` / \`${result.restores.incremental.id}\`.`,
    '',
    '### 4. Additional Assertions',
    '',
    `- Empty target node verified before restore (\`system.tables\` count = 0): **${result.checks.targetStartedEmpty ? 'PASS' : 'FAIL'}**`,
    `- ClickHouse \`26.3\` LTS version pin verified on both source and target nodes: **${result.checks.pinnedLine263Verified ? 'PASS' : 'FAIL'}**`,
    `- Multipart create/upload-part requests observed: **${result.checks.multipartUploadExercised ? 'YES' : 'NO (not demonstrated)'}**`,
    `- Lightweight \`DELETE\` mask preserved across incremental backup + restore: **PASS** (${result.checks.lightweightDeleteRowsRemoved.toLocaleString('en-US')} rows remained deleted)`,
    `- Materialized View (\`template_counts_1m_mv\`) did not double-count on \`RESTORE\`: **PASS** (${Number(rIncr.template_counts_1m.total_record_count).toLocaleString('en-US')} == ${Number(rIncr.logs.row_count).toLocaleString('en-US')})`,
    `- Aggregate states (\`AggregateFunction(uniq, String)\` in \`event_counts_1m\`) survived backup + restore: **PASS**`,
    '',
    '## Limitations & Missing Live Endpoint Disclosure',
    '',
    ...(isLocalOnly
      ? [
          '- **Live Cloudflare R2 (`us` jurisdiction) endpoint not tested yet:** This invocation did not contact R2 or read R2 credentials. Local MinIO validates ClickHouse `26.3.72.6` `BACKUP ... TO S3` / `base_backup` / `RESTORE ... FROM S3`, named collections, lightweight-delete visibility, text search results, MV non-duplication, and aggregate-state restoration, **but MinIO cannot certify Cloudflare R2 S3 API quirks** (no tagging/versioning/object lock, composite checksum behavior, 1 write/s per key limit, strict equal-size multipart enforcement).',
          '- **Live OVHcloud US Object Storage fallback not tested yet:** This invocation did not contact OVHcloud. Per §15 and T0.3.9, if the live R2 multi-GB run fails, repeat the exact harness with `--target ovh` and record the outcome here.',
          '- **Multi-GB scale pending live run:** Local disposable results do not qualify the remote multi-GB gate. Before closing T0.3.9 and entering Private Beta (§15), run `--scale multi-gb` against the live R2 `us` bucket (and OVHcloud fallback if R2 fails).',
          '- **Single-node `MergeTree` vs production `ReplicatedMergeTree`:** Local disposable verification uses single-node `MergeTree` / `SummingMergeTree` / `AggregatingMergeTree` per §6 ("A single-node ClickHouse container runs the same DDL (A5)"). This historical fixture (including its MV and pre-delete event rollup) is not the current production DDL, dirty-rollup/replay protocol, token-deduplication state, or multi-replica recovery qualification.',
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
    'node evals/gates/backup/run.mjs --target minio --scale standard --allow-local-run --write-report run-local.md --write-json run-local.json',
    '',
    '# 2. Live Cloudflare R2 (us jurisdiction, multi-GB scale per §15):',
    '#    Export R2_ACCOUNT_ID, R2_BUCKET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY first.',
    'node evals/gates/backup/run.mjs --target r2 --scale multi-gb --allow-local-run --allow-remote-write --write-report run-live.md --write-json run-live.json',
    '#    If R2 rejects default AWS SDK checksums, retry with R2_DISABLE_CHECKSUM=1.',
    '',
    '# 3. Fallback: Live OVHcloud US Object Storage ($8.11/TB-month per §15, T0.3.9):',
    '#    Export OVH_S3_ENDPOINT, OVH_S3_REGION, OVH_S3_BUCKET, OVH_S3_ACCESS_KEY_ID, OVH_S3_SECRET_ACCESS_KEY first.',
    'node evals/gates/backup/run.mjs --target ovh --scale multi-gb --allow-local-run --allow-remote-write --write-report run-fallback.md --write-json run-fallback.json',
    '```',
    '',
  ];

  return lines.join('\n');
}
