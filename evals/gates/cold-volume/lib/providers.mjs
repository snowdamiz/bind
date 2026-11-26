// Reusable cold-volume object-storage provider definitions for T0.3.12 (§6, §16, §21).
//
// Priority order for the LIVE provider gate (§6, §21):
//   1. r2  — Cloudflare R2 (`us` jurisdiction)
//   2. ovh — OVHcloud US Object Storage Standard
//   3. b2  — Backblaze B2 S3-compatible API (US region)
//
// `local-minio` is strictly a LOCAL WITNESS for verifying ClickHouse 26.3 storage policy,
// cold relocation, merges, read cache, lightweight deletes + APPLY DELETED MASK, and
// backup/restore mechanics. It CANNOT select a launch provider or alter §16 pricing.

export const LIVE_PROVIDER_ORDER = Object.freeze(["r2", "ovh", "b2"]);

export const PROVIDERS = Object.freeze({
  r2: Object.freeze({
    id: "r2",
    displayName: "Cloudflare R2 (us jurisdiction)",
    kind: "live_provider",
    priority: 1,
    canSelectLaunchProvider: true,
    canChangePricing: true,
    defaultRegion: "auto",
    jurisdiction: "us",
    requiresAccountId: true,
    requiresRegion: false,
    sendMetadata: false,
    // R2 requires uniform multipart part sizing and lacks tagging/versioning/object-lock (§6, research/us-hosting.md).
    minUploadPartSizeBytes: 16 * 1024 * 1024,
    maxSinglePartUploadSizeBytes: 16 * 1024 * 1024,
    checkObjectsAfterUpload: true,
    supportsBatchDelete: true,
    defaultColdBucket: "bind-cold-events-us",
    defaultBackupBucket: "bind-backups-us",
    buildBaseEndpoint({ accountId }) {
      assertSafeToken(accountId, "accountId", /^[a-f0-9]{16,64}$|^[a-z0-9][a-z0-9-]{2,62}$/i);
      return `https://${accountId}.us.r2.cloudflarestorage.com`;
    },
    validateEndpointUrl(urlString) {
      const u = parseStrictUrl(urlString, "https:");
      if (!u.hostname.endsWith(".us.r2.cloudflarestorage.com")) {
        throw new Error(
          `R2 cold volume must use the 'us' jurisdiction endpoint (*.us.r2.cloudflarestorage.com); got host '${u.hostname}'`
        );
      }
      return u;
    },
    notes: [
      "Jurisdiction fixed to `us` at bucket creation (`<account_id>.us.r2.cloudflarestorage.com`).",
      "Region must be `auto`; `send_metadata=false` avoids unsupported S3 metadata/tagging quirks.",
      "Zero-copy replication is disabled (`allow_remote_fs_zero_copy_replication=0`); each replica keeps its own copy (§6).",
      "Class A ($4.50/M) covers writes and listings; Class B ($0.36/M) covers reads; DeleteObject(s) are free on R2.",
    ],
  }),

  ovh: Object.freeze({
    id: "ovh",
    displayName: "OVHcloud US Object Storage (Standard)",
    kind: "live_provider",
    priority: 2,
    canSelectLaunchProvider: true,
    canChangePricing: true,
    defaultRegion: "us-east-va",
    jurisdiction: "us",
    requiresAccountId: false,
    requiresRegion: true,
    sendMetadata: false,
    minUploadPartSizeBytes: 16 * 1024 * 1024,
    maxSinglePartUploadSizeBytes: 16 * 1024 * 1024,
    checkObjectsAfterUpload: true,
    supportsBatchDelete: true,
    defaultColdBucket: "bind-cold-events-ovh-us",
    defaultBackupBucket: "bind-backups-ovh-us",
    allowedRegions: Object.freeze(["us-east-va", "us-west-or"]),
    buildBaseEndpoint({ region }) {
      const r = region || "us-east-va";
      if (!this.allowedRegions.includes(r)) {
        throw new Error(
          `OVHcloud US region must be one of ${this.allowedRegions.join(", ")}; got '${r}'`
        );
      }
      return `https://s3.${r}.io.cloud.ovh.us`;
    },
    validateEndpointUrl(urlString) {
      const u = parseStrictUrl(urlString, "https:");
      if (!/^s3\.us-(east-va|west-or)\.io\.cloud\.ovh\.us$/.test(u.hostname)) {
        throw new Error(
          `OVHcloud US endpoint must match s3.us-(east-va|west-or).io.cloud.ovh.us; got host '${u.hostname}'`
        );
      }
      return u;
    },
    notes: [
      "First fallback if Cloudflare R2 fails T0.3.12 (§6, §21).",
      "Co-located with OVHcloud US bare-metal hosts (Vint Hill VA / Hillsboro OR).",
      "Zero-copy replication stays disabled (`allow_remote_fs_zero_copy_replication=0`).",
    ],
  }),

  b2: Object.freeze({
    id: "b2",
    displayName: "Backblaze B2 (S3-compatible US)",
    kind: "live_provider",
    priority: 3,
    canSelectLaunchProvider: true,
    canChangePricing: true,
    defaultRegion: "us-east-005",
    jurisdiction: "us",
    requiresAccountId: false,
    requiresRegion: true,
    sendMetadata: false,
    minUploadPartSizeBytes: 16 * 1024 * 1024,
    maxSinglePartUploadSizeBytes: 16 * 1024 * 1024,
    checkObjectsAfterUpload: true,
    supportsBatchDelete: true,
    defaultColdBucket: "bind-cold-events-b2-us",
    defaultBackupBucket: "bind-backups-b2-us",
    buildBaseEndpoint({ region }) {
      const r = region || "us-east-005";
      assertSafeToken(r, "region", /^us-(east|west)-[0-9]{3}$/);
      return `https://s3.${r}.backblazeb2.com`;
    },
    validateEndpointUrl(urlString) {
      const u = parseStrictUrl(urlString, "https:");
      if (!/^s3\.us-(east|west)-[0-9]{3}\.backblazeb2\.com$/.test(u.hostname)) {
        throw new Error(
          `Backblaze B2 US endpoint must match s3.us-(east|west)-NNN.backblazeb2.com; got host '${u.hostname}'`
        );
      }
      return u;
    },
    notes: [
      "Second fallback if both Cloudflare R2 and OVHcloud US fail T0.3.12 (§6, §21).",
      "Uses Backblaze B2 US S3-compatible endpoint; verify egress allowance against monthly delete pass bandwidth.",
      "Zero-copy replication stays disabled (`allow_remote_fs_zero_copy_replication=0`).",
    ],
  }),

  "local-minio": Object.freeze({
    id: "local-minio",
    displayName: "Local MinIO Witness (non-provider local harness)",
    kind: "local_witness",
    priority: null,
    canSelectLaunchProvider: false,
    canChangePricing: false,
    defaultRegion: "us-east-1",
    jurisdiction: "local-loopback",
    requiresAccountId: false,
    requiresRegion: false,
    sendMetadata: false,
    minUploadPartSizeBytes: 16 * 1024 * 1024,
    maxSinglePartUploadSizeBytes: 16 * 1024 * 1024,
    checkObjectsAfterUpload: true,
    supportsBatchDelete: true,
    defaultColdBucket: "bind-cold-events-local",
    defaultBackupBucket: "bind-backups-local",
    buildBaseEndpoint({ endpoint }) {
      return endpoint || "http://minio:9000";
    },
    validateEndpointUrl(urlString) {
      const u = parseStrictUrl(urlString, "http:");
      const allowedHosts = new Set(["minio", "127.0.0.1", "localhost"]);
      if (!allowedHosts.has(u.hostname)) {
        throw new Error(
          `local-minio endpoint must target local MinIO ('minio', '127.0.0.1', or 'localhost'); got '${u.hostname}'`
        );
      }
      return u;
    },
    notes: [
      "LOCAL WITNESS ONLY: proves ClickHouse 26.3 cold-disk relocation, merges, read cache, lightweight deletes, APPLY DELETED MASK, and backup/restore mechanics locally.",
      "Cannot select a launch object-storage provider (R2 / OVH / B2).",
      "Cannot change section 16 pricing or the planning vs fallback cost decision.",
    ],
  }),
});

export function getProvider(providerId) {
  const spec = PROVIDERS[providerId];
  if (!spec) {
    throw new Error(
      `Unknown provider '${providerId}'. Supported providers: ${Object.keys(PROVIDERS).join(", ")}`
    );
  }
  return spec;
}

export function assertSafeToken(value, name, pattern) {
  if (typeof value !== "string" || value.length === 0) {
    throw new Error(`Missing required '${name}' value`);
  }
  if (!pattern.test(value)) {
    throw new Error(`Invalid '${name}' value '${value}'`);
  }
}

export function sanitizePathSegment(value, name) {
  assertSafeToken(value, name, /^[a-z0-9][a-z0-9._-]{0,126}$/i);
  return value;
}

export function sanitizePrefix(value) {
  if (!value) return "";
  const trimmed = value.replace(/^\/+|\/+$/g, "");
  if (trimmed.length === 0) return "";
  for (const seg of trimmed.split("/")) {
    sanitizePathSegment(seg, "prefix segment");
  }
  return trimmed;
}

function parseStrictUrl(urlString, requiredProtocol) {
  let u;
  try {
    u = new URL(urlString);
  } catch {
    throw new Error(`Invalid endpoint URL '${urlString}'`);
  }
  if (u.protocol !== requiredProtocol) {
    throw new Error(
      `Endpoint URL must use '${requiredProtocol}' protocol; got '${u.protocol}'`
    );
  }
  if (u.username || u.password) {
    throw new Error("Endpoint URL must never embed credentials");
  }
  return u;
}

/**
 * Resolve a validated provider configuration with endpoints for cold disk and backups.
 * Never embeds or returns secret credential values.
 */
export function resolveProviderConfig(options) {
  const provider = getProvider(options.provider);
  const region = options.region || provider.defaultRegion;
  const coldBucket = sanitizePathSegment(
    options.coldBucket || provider.defaultColdBucket,
    "coldBucket"
  );
  const backupBucket = sanitizePathSegment(
    options.backupBucket || provider.defaultBackupBucket,
    "backupBucket"
  );
  const coldPrefix = sanitizePrefix(options.coldPrefix || "events-cold");
  const backupPrefix = sanitizePrefix(options.backupPrefix || "events-backups");

  const baseEndpoint = options.endpoint
    ? options.endpoint.replace(/\/+$/, "")
    : provider.buildBaseEndpoint({
        accountId: options.accountId,
        region,
        endpoint: options.endpoint,
      });

  provider.validateEndpointUrl(baseEndpoint);

  const coldEndpoint = coldPrefix
    ? `${baseEndpoint}/${coldBucket}/${coldPrefix}/`
    : `${baseEndpoint}/${coldBucket}/`;

  const backupBaseUrl = backupPrefix
    ? `${baseEndpoint}/${backupBucket}/${backupPrefix}`
    : `${baseEndpoint}/${backupBucket}`;

  return Object.freeze({
    providerId: provider.id,
    displayName: provider.displayName,
    kind: provider.kind,
    priority: provider.priority,
    canSelectLaunchProvider: provider.canSelectLaunchProvider,
    canChangePricing: provider.canChangePricing,
    jurisdiction: provider.jurisdiction,
    region,
    baseEndpoint,
    coldBucket,
    coldPrefix,
    coldEndpoint,
    backupBucket,
    backupPrefix,
    backupBaseUrl,
    sendMetadata: provider.sendMetadata,
    minUploadPartSizeBytes: provider.minUploadPartSizeBytes,
    maxSinglePartUploadSizeBytes: provider.maxSinglePartUploadSizeBytes,
    checkObjectsAfterUpload: provider.checkObjectsAfterUpload,
    supportsBatchDelete: provider.supportsBatchDelete,
    cacheMaxSize: options.cacheMaxSize || "256Mi",
    cachePath: options.cachePath || "/var/lib/clickhouse/caches/s3_cold_cache/",
    notes: provider.notes,
  });
}
