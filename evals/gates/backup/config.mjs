import crypto from 'node:crypto';

export const PINNED_CLICKHOUSE_LINE = '26.3';
export const DEFAULT_CLICKHOUSE_IMAGE = 'clickhouse/clickhouse-server:26.3.72.6';
export const DEFAULT_MINIO_IMAGE =
  'cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0';

export const VALID_TARGETS = ['minio', 'r2', 'ovh', 's3'];

export const SCALES = {
  smoke: {
    name: 'smoke',
    logsPhase1: 20_000,
    eventsPhase1: 20_000,
    logsPhase2: 5_000,
    eventsPhase2: 5_000,
    payloadBytes: 128,
  },
  standard: {
    name: 'standard',
    logsPhase1: 100_000,
    eventsPhase1: 100_000,
    logsPhase2: 25_000,
    eventsPhase2: 25_000,
    payloadBytes: 256,
  },
  'multi-gb': {
    name: 'multi-gb',
    logsPhase1: 4_000_000,
    eventsPhase1: 4_000_000,
    logsPhase2: 500_000,
    eventsPhase2: 500_000,
    payloadBytes: 512,
  },
};

export function generateRunId(now = new Date()) {
  const stamp = now.toISOString().replace(/[-:]/g, '').replace(/\.\d+Z$/, 'Z');
  const suffix = crypto.randomBytes(3).toString('hex');
  return `${stamp}-${suffix}`;
}

export function assertPinnedClickHouseImage(image) {
  if (typeof image !== 'string' || image.trim().length === 0) {
    throw new Error('ClickHouse image must be a non-empty string.');
  }
  const trimmed = image.trim();
  // Match tag portion after the last colon (ignoring port or digest).
  const withoutDigest = trimmed.split('@')[0];
  const lastSlash = withoutDigest.lastIndexOf('/');
  const lastColon = withoutDigest.lastIndexOf(':');
  if (lastColon <= lastSlash) {
    throw new Error(
      `ClickHouse image "${trimmed}" must include an explicit ${PINNED_CLICKHOUSE_LINE}.x tag (plan §15 pins the ${PINNED_CLICKHOUSE_LINE} LTS line).`,
    );
  }
  const tag = withoutDigest.slice(lastColon + 1);
  if (!/^26\.3(\.\d+)*(-[a-z0-9._-]+)?$/i.test(tag)) {
    throw new Error(
      `ClickHouse image "${trimmed}" has tag "${tag}", which violates the pinned ${PINNED_CLICKHOUSE_LINE} LTS line (docs/plan/15-reliability-operations.md).`,
    );
  }
  return trimmed;
}

export function assertPinnedClickHouseVersion(versionString) {
  const clean = String(versionString ?? '').trim();
  if (!clean.startsWith(`${PINNED_CLICKHOUSE_LINE}.`)) {
    throw new Error(
      `ClickHouse server reported version "${clean}", expected pinned ${PINNED_CLICKHOUSE_LINE}.x LTS line.`,
    );
  }
  return clean;
}

export function sanitizeIdentifier(name, label = 'identifier') {
  if (!/^[a-zA-Z_][a-zA-Z0-9_]{0,62}$/.test(name)) {
    throw new Error(`Invalid ${label} "${name}". Must match ^[a-zA-Z_][a-zA-Z0-9_]{0,62}$.`);
  }
  return name;
}

export function normalizePrefix(prefix) {
  return String(prefix ?? '')
    .trim()
    .replace(/^\/+/, '')
    .replace(/\/+$/, '');
}

export function stripTrailingSlash(url) {
  return String(url ?? '').trim().replace(/\/+$/, '');
}

export function xmlEscape(value) {
  return String(value)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
}

function parseOptionalInt(value, label) {
  if (value === undefined || value === null || value === '') return undefined;
  const parsed = Number.parseInt(String(value), 10);
  if (!Number.isFinite(parsed) || parsed < 0) {
    throw new Error(`Invalid integer for ${label}: "${value}"`);
  }
  return parsed;
}

function parseBoolEnv(value, defaultValue = false) {
  if (value === undefined || value === null || value === '') return defaultValue;
  const norm = String(value).trim().toLowerCase();
  if (['1', 'true', 'yes', 'on'].includes(norm)) return true;
  if (['0', 'false', 'no', 'off'].includes(norm)) return false;
  return defaultValue;
}

export function parseCliArgs(argv) {
  const args = {
    target: 'minio',
    scale: 'standard',
    database: 'bind_backup_gate',
    clickhouseImage: process.env.CLICKHOUSE_IMAGE || DEFAULT_CLICKHOUSE_IMAGE,
    minioImage: process.env.MINIO_IMAGE || DEFAULT_MINIO_IMAGE,
    dryRun: false,
    allowRemoteWrite: false,
    keepOnFail: false,
    writeReport: null,
    writeJson: null,
    help: false,
    overrides: {},
  };

  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) {
        throw new Error(`Missing value for flag ${token}`);
      }
      i += 1;
      return argv[i];
    };

    switch (token) {
      case '-h':
      case '--help':
        args.help = true;
        break;
      case '--target':
        args.target = next().toLowerCase();
        break;
      case '--scale':
        args.scale = next().toLowerCase();
        break;
      case '--database':
        args.database = next();
        break;
      case '--clickhouse-image':
        args.clickhouseImage = next();
        break;
      case '--minio-image':
        args.minioImage = next();
        break;
      case '--logs-phase1':
        args.overrides.logsPhase1 = parseOptionalInt(next(), '--logs-phase1');
        break;
      case '--events-phase1':
        args.overrides.eventsPhase1 = parseOptionalInt(next(), '--events-phase1');
        break;
      case '--logs-phase2':
        args.overrides.logsPhase2 = parseOptionalInt(next(), '--logs-phase2');
        break;
      case '--events-phase2':
        args.overrides.eventsPhase2 = parseOptionalInt(next(), '--events-phase2');
        break;
      case '--payload-bytes':
        args.overrides.payloadBytes = parseOptionalInt(next(), '--payload-bytes');
        break;
      case '--dry-run':
        args.dryRun = true;
        break;
      case '--allow-remote-write':
        args.allowRemoteWrite = true;
        break;
      case '--keep-on-fail':
        args.keepOnFail = true;
        break;
      case '--write-report':
        args.writeReport = next();
        break;
      case '--write-json':
        args.writeJson = next();
        break;
      default:
        throw new Error(`Unknown CLI argument: ${token}`);
    }
  }

  if (!VALID_TARGETS.includes(args.target)) {
    throw new Error(`Invalid --target "${args.target}". Expected one of: ${VALID_TARGETS.join(', ')}`);
  }
  if (!SCALES[args.scale]) {
    throw new Error(`Invalid --scale "${args.scale}". Expected one of: ${Object.keys(SCALES).join(', ')}`);
  }

  args.database = sanitizeIdentifier(args.database, '--database');
  args.clickhouseImage = assertPinnedClickHouseImage(args.clickhouseImage);

  const baseScale = SCALES[args.scale];
  args.workload = {
    scale: baseScale.name,
    logsPhase1: args.overrides.logsPhase1 ?? baseScale.logsPhase1,
    eventsPhase1: args.overrides.eventsPhase1 ?? baseScale.eventsPhase1,
    logsPhase2: args.overrides.logsPhase2 ?? baseScale.logsPhase2,
    eventsPhase2: args.overrides.eventsPhase2 ?? baseScale.eventsPhase2,
    payloadBytes: args.overrides.payloadBytes ?? baseScale.payloadBytes,
  };

  return args;
}

export function resolveTargetConfig({ target, runId, minioContainerName }, env = process.env) {
  const errors = [];
  const missingEnv = [];
  const prefixDefault = `backup-gate/${runId}`;

  if (target === 'minio') {
    const containerHost = minioContainerName || `bind-backup-minio-${runId.toLowerCase()}`;
    const bucket = normalizePrefix(env.MINIO_BUCKET || 'backups') || 'backups';
    const prefix = normalizePrefix(env.MINIO_PREFIX || prefixDefault);
    // Disposable local-only credentials scoped to this single ephemeral container.
    const accessKeyId = env.MINIO_ROOT_USER || 'bindlocalbackup';
    const secretAccessKey =
      env.MINIO_ROOT_PASSWORD || `local-${crypto.randomBytes(12).toString('hex')}`;
    const internalEndpoint = `http://${containerHost}:9000`;
    const strictUploadPartSize =
      parseOptionalInt(env.MINIO_STRICT_UPLOAD_PART_SIZE, 'MINIO_STRICT_UPLOAD_PART_SIZE') ??
      5_242_880;
    const maxSinglePartUploadSize =
      parseOptionalInt(env.MINIO_MAX_SINGLE_PART_UPLOAD_SIZE, 'MINIO_MAX_SINGLE_PART_UPLOAD_SIZE') ??
      5_242_880;

    return {
      ok: true,
      errors,
      missingEnv,
      config: {
        target: 'minio',
        providerLabel: 'Local disposable MinIO (S3-compatible)',
        isRemote: false,
        endpoint: internalEndpoint,
        endpointDisplay: internalEndpoint,
        bucket,
        prefix,
        region: 'us-east-1',
        accessKeyId,
        secretAccessKey,
        strictUploadPartSize,
        maxSinglePartUploadSize,
        disableChecksum: false,
        checkObjectsAfterUpload: true,
        allowS3NativeCopy: false,
        fullUrl: `${internalEndpoint}/${bucket}/${prefix}/full`,
        incrementalUrl: `${internalEndpoint}/${bucket}/${prefix}/incremental`,
        fullUrlDisplay: `${internalEndpoint}/${bucket}/${prefix}/full`,
        incrementalUrlDisplay: `${internalEndpoint}/${bucket}/${prefix}/incremental`,
      },
    };
  }

  if (target === 'r2') {
    const accountId = (env.R2_ACCOUNT_ID || '').trim();
    const jurisdiction = (env.R2_JURISDICTION || 'us').trim().toLowerCase();
    const explicitEndpoint = stripTrailingSlash(env.R2_S3_ENDPOINT || '');
    const bucket = normalizePrefix(env.R2_BUCKET || '');
    const accessKeyId = (env.R2_ACCESS_KEY_ID || '').trim();
    const secretAccessKey = (env.R2_SECRET_ACCESS_KEY || '').trim();
    const prefix = normalizePrefix(env.R2_PREFIX || prefixDefault);
    const allowNonUs = parseBoolEnv(env.R2_ALLOW_NON_US_ENDPOINT, false);

    if (!explicitEndpoint && !accountId) {
      missingEnv.push('R2_ACCOUNT_ID (or R2_S3_ENDPOINT)');
    }
    if (!bucket) missingEnv.push('R2_BUCKET');
    if (!accessKeyId) missingEnv.push('R2_ACCESS_KEY_ID');
    if (!secretAccessKey) missingEnv.push('R2_SECRET_ACCESS_KEY');

    const endpoint =
      explicitEndpoint ||
      (accountId ? `https://${accountId}.${jurisdiction}.r2.cloudflarestorage.com` : '');

    if (endpoint && !endpoint.startsWith('https://')) {
      errors.push(`R2 endpoint must use https:// (got "${endpoint}").`);
    }
    if (
      endpoint &&
      !allowNonUs &&
      !/^https:\/\/[^/]+\.us\.r2\.cloudflarestorage\.com$/i.test(endpoint)
    ) {
      errors.push(
        `R2 endpoint "${endpoint}" does not match the required US jurisdiction host (*.us.r2.cloudflarestorage.com per docs/plan/03-tech-stack.md and §15). Set R2_ALLOW_NON_US_ENDPOINT=1 only for non-US experiments.`,
      );
    }

    const strictUploadPartSize =
      parseOptionalInt(env.R2_STRICT_UPLOAD_PART_SIZE, 'R2_STRICT_UPLOAD_PART_SIZE') ?? 16_777_216;
    const maxSinglePartUploadSize =
      parseOptionalInt(env.R2_MAX_SINGLE_PART_UPLOAD_SIZE, 'R2_MAX_SINGLE_PART_UPLOAD_SIZE') ??
      16_777_216;
    const disableChecksum = parseBoolEnv(env.R2_DISABLE_CHECKSUM, false);

    if (missingEnv.length > 0) {
      errors.push(
        `Missing live Cloudflare R2 configuration: ${missingEnv.join(', ')}. Live R2 endpoint/bucket must be provisioned by founder step T0.4.1.`,
      );
    }

    const displayEndpoint = endpoint
      ? endpoint.replace(/https:\/\/([^.]+)\./, 'https://<R2_ACCOUNT_ID>.')
      : 'https://<R2_ACCOUNT_ID>.us.r2.cloudflarestorage.com';
    const displayBucket = bucket || '<R2_BUCKET>';

    return {
      ok: errors.length === 0,
      errors,
      missingEnv,
      config: {
        target: 'r2',
        providerLabel: 'Cloudflare R2 (us jurisdiction)',
        isRemote: true,
        endpoint,
        endpointDisplay: displayEndpoint,
        bucket,
        prefix,
        region: 'auto',
        accessKeyId,
        secretAccessKey,
        strictUploadPartSize,
        maxSinglePartUploadSize,
        disableChecksum,
        checkObjectsAfterUpload: true,
        allowS3NativeCopy: parseBoolEnv(env.R2_ALLOW_NATIVE_COPY, false),
        fullUrl: endpoint && bucket ? `${endpoint}/${bucket}/${prefix}/full` : '',
        incrementalUrl: endpoint && bucket ? `${endpoint}/${bucket}/${prefix}/incremental` : '',
        fullUrlDisplay: `${displayEndpoint}/${displayBucket}/${prefix}/full`,
        incrementalUrlDisplay: `${displayEndpoint}/${displayBucket}/${prefix}/incremental`,
      },
    };
  }

  if (target === 'ovh') {
    const endpoint = stripTrailingSlash(env.OVH_S3_ENDPOINT || '');
    const region = (env.OVH_S3_REGION || '').trim();
    const bucket = normalizePrefix(env.OVH_S3_BUCKET || '');
    const accessKeyId = (env.OVH_S3_ACCESS_KEY_ID || '').trim();
    const secretAccessKey = (env.OVH_S3_SECRET_ACCESS_KEY || '').trim();
    const prefix = normalizePrefix(env.OVH_S3_PREFIX || prefixDefault);

    if (!endpoint) missingEnv.push('OVH_S3_ENDPOINT');
    if (!region) missingEnv.push('OVH_S3_REGION');
    if (!bucket) missingEnv.push('OVH_S3_BUCKET');
    if (!accessKeyId) missingEnv.push('OVH_S3_ACCESS_KEY_ID');
    if (!secretAccessKey) missingEnv.push('OVH_S3_SECRET_ACCESS_KEY');

    if (endpoint && !endpoint.startsWith('https://')) {
      errors.push(`OVHcloud Object Storage endpoint must use https:// (got "${endpoint}").`);
    }

    if (missingEnv.length > 0) {
      errors.push(
        `Missing live OVHcloud US Object Storage configuration: ${missingEnv.join(', ')}. OVHcloud US Object Storage is the §15/T0.3.9 fallback if R2 fails.`,
      );
    }

    const strictUploadPartSize =
      parseOptionalInt(env.OVH_STRICT_UPLOAD_PART_SIZE, 'OVH_STRICT_UPLOAD_PART_SIZE') ?? 0;
    const maxSinglePartUploadSize =
      parseOptionalInt(env.OVH_MAX_SINGLE_PART_UPLOAD_SIZE, 'OVH_MAX_SINGLE_PART_UPLOAD_SIZE') ??
      33_554_432;
    const disableChecksum = parseBoolEnv(env.OVH_DISABLE_CHECKSUM, false);
    const displayEndpoint = endpoint || 'https://s3.<OVH_S3_REGION>.io.cloud.ovh.us';
    const displayBucket = bucket || '<OVH_S3_BUCKET>';

    return {
      ok: errors.length === 0,
      errors,
      missingEnv,
      config: {
        target: 'ovh',
        providerLabel: 'OVHcloud US Object Storage (fallback)',
        isRemote: true,
        endpoint,
        endpointDisplay: displayEndpoint,
        bucket,
        prefix,
        region: region || 'us-east-va',
        accessKeyId,
        secretAccessKey,
        strictUploadPartSize,
        maxSinglePartUploadSize,
        disableChecksum,
        checkObjectsAfterUpload: true,
        allowS3NativeCopy: parseBoolEnv(env.OVH_ALLOW_NATIVE_COPY, false),
        fullUrl: endpoint && bucket ? `${endpoint}/${bucket}/${prefix}/full` : '',
        incrementalUrl: endpoint && bucket ? `${endpoint}/${bucket}/${prefix}/incremental` : '',
        fullUrlDisplay: `${displayEndpoint}/${displayBucket}/${prefix}/full`,
        incrementalUrlDisplay: `${displayEndpoint}/${displayBucket}/${prefix}/incremental`,
      },
    };
  }

  // Generic S3-compatible endpoint
  const endpoint = stripTrailingSlash(env.S3_ENDPOINT || '');
  const region = (env.S3_REGION || 'us-east-1').trim();
  const bucket = normalizePrefix(env.S3_BUCKET || '');
  const accessKeyId = (env.S3_ACCESS_KEY_ID || '').trim();
  const secretAccessKey = (env.S3_SECRET_ACCESS_KEY || '').trim();
  const prefix = normalizePrefix(env.S3_PREFIX || prefixDefault);

  if (!endpoint) missingEnv.push('S3_ENDPOINT');
  if (!bucket) missingEnv.push('S3_BUCKET');
  if (!accessKeyId) missingEnv.push('S3_ACCESS_KEY_ID');
  if (!secretAccessKey) missingEnv.push('S3_SECRET_ACCESS_KEY');

  if (missingEnv.length > 0) {
    errors.push(`Missing S3 configuration: ${missingEnv.join(', ')}.`);
  }

  const strictUploadPartSize =
    parseOptionalInt(env.S3_STRICT_UPLOAD_PART_SIZE, 'S3_STRICT_UPLOAD_PART_SIZE') ?? 0;
  const maxSinglePartUploadSize =
    parseOptionalInt(env.S3_MAX_SINGLE_PART_UPLOAD_SIZE, 'S3_MAX_SINGLE_PART_UPLOAD_SIZE') ??
    33_554_432;
  const disableChecksum = parseBoolEnv(env.S3_DISABLE_CHECKSUM, false);

  return {
    ok: errors.length === 0,
    errors,
    missingEnv,
    config: {
      target: 's3',
      providerLabel: 'Generic S3-compatible Object Storage',
      isRemote: true,
      endpoint,
      endpointDisplay: endpoint || 'https://<S3_ENDPOINT>',
      bucket,
      prefix,
      region,
      accessKeyId,
      secretAccessKey,
      strictUploadPartSize,
      maxSinglePartUploadSize,
      disableChecksum,
      checkObjectsAfterUpload: true,
      allowS3NativeCopy: parseBoolEnv(env.S3_ALLOW_NATIVE_COPY, false),
      fullUrl: endpoint && bucket ? `${endpoint}/${bucket}/${prefix}/full` : '',
      incrementalUrl: endpoint && bucket ? `${endpoint}/${bucket}/${prefix}/incremental` : '',
      fullUrlDisplay: `${endpoint || 'https://<S3_ENDPOINT>'}/${bucket || '<S3_BUCKET>'}/${prefix}/full`,
      incrementalUrlDisplay: `${endpoint || 'https://<S3_ENDPOINT>'}/${bucket || '<S3_BUCKET>'}/${prefix}/incremental`,
    },
  };
}

export function renderClickHouseServerConfigXml(targetConfig, { redact = false } = {}) {
  const endpointUrl = redact ? targetConfig.endpointDisplay : targetConfig.endpoint;
  const fullUrl = redact ? targetConfig.fullUrlDisplay : targetConfig.fullUrl;
  const incrUrl = redact ? targetConfig.incrementalUrlDisplay : targetConfig.incrementalUrl;
  const accessKey = redact ? '<REDACTED_ACCESS_KEY_ID>' : targetConfig.accessKeyId;
  const secretKey = redact ? '<REDACTED_SECRET_ACCESS_KEY>' : targetConfig.secretAccessKey;

  return `<clickhouse>
    <s3>
        <bind_backup_endpoint>
            <endpoint>${xmlEscape(`${endpointUrl}/`)}</endpoint>
            <region>${xmlEscape(targetConfig.region)}</region>
            <use_environment_credentials>false</use_environment_credentials>
            <connect_timeout_ms>10000</connect_timeout_ms>
            <request_timeout_ms>60000</request_timeout_ms>
            <single_read_retries>4</single_read_retries>
        </bind_backup_endpoint>
    </s3>
    <named_collections>
        <bind_backup_full>
            <url>${xmlEscape(fullUrl)}</url>
            <access_key_id>${xmlEscape(accessKey)}</access_key_id>
            <secret_access_key>${xmlEscape(secretKey)}</secret_access_key>
        </bind_backup_full>
        <bind_backup_incr>
            <url>${xmlEscape(incrUrl)}</url>
            <access_key_id>${xmlEscape(accessKey)}</access_key_id>
            <secret_access_key>${xmlEscape(secretKey)}</secret_access_key>
        </bind_backup_incr>
    </named_collections>
    <backups>
        <allow_s3_native_copy>${targetConfig.allowS3NativeCopy ? 'true' : 'false'}</allow_s3_native_copy>
    </backups>
</clickhouse>
`;
}

export function renderClickHouseUsersConfigXml(targetConfig) {
  const strictLine =
    targetConfig.strictUploadPartSize > 0
      ? `\n            <s3_strict_upload_part_size>${targetConfig.strictUploadPartSize}</s3_strict_upload_part_size>`
      : '';

  return `<clickhouse>
    <profiles>
        <default>
            <enable_full_text_index>1</enable_full_text_index>
            <s3_max_single_part_upload_size>${targetConfig.maxSinglePartUploadSize}</s3_max_single_part_upload_size>${strictLine}
            <s3_disable_checksum>${targetConfig.disableChecksum ? 1 : 0}</s3_disable_checksum>
            <s3_check_objects_after_upload>${targetConfig.checkObjectsAfterUpload ? 1 : 0}</s3_check_objects_after_upload>
        </default>
    </profiles>
    <users>
        <default>
            <named_collection_control>1</named_collection_control>
        </default>
    </users>
</clickhouse>
`;
}

export function renderBackupSql(database) {
  const db = sanitizeIdentifier(database, 'database');
  return {
    fullBackup: `BACKUP DATABASE ${db} TO S3(bind_backup_full) SETTINGS allow_s3_native_copy = 0`,
    incrementalBackup: `BACKUP DATABASE ${db} TO S3(bind_backup_incr) SETTINGS base_backup = S3(bind_backup_full), allow_s3_native_copy = 0`,
    restoreFull: `RESTORE DATABASE ${db} AS ${db}_full FROM S3(bind_backup_full)`,
    restoreIncremental: `RESTORE DATABASE ${db} FROM S3(bind_backup_incr)`,
  };
}

export function redactSecrets(text, secrets = []) {
  let out = String(text ?? '');
  for (const secret of secrets) {
    if (typeof secret === 'string' && secret.length >= 4) {
      out = out.replaceAll(secret, '<REDACTED>');
    }
  }
  return out;
}
