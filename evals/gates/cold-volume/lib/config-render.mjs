// Renders ClickHouse 26.3 storage policy (`hot_cold` + `s3_cold_cache`), S3 settings,
// and backup named collection / disk configuration for R2, OVHcloud US, Backblaze B2,
// and local MinIO.
//
// Security invariant:
//   - Reusable rendered templates (`mode: "template"`) NEVER contain credential values.
//     They reference systemd-delivered include files (`incl="..."`) or `from_env="..."`.
//   - Runtime secret XML (`renderRuntimeSecretsXml`) reads credentials ONLY from explicit
//     in-memory values sourced from 0600 secret files or ephemeral CSPRNG generation,
//     and is written ONLY to an ephemeral 0700 temp directory mounted into the container
//     and removed on exit. Never logged, never committed, never passed in process args.

import fs from "node:fs";
import path from "node:path";

export function xmlEscape(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}

function assertValidCacheSize(size) {
  if (typeof size !== "string" || !/^[1-9][0-9]*(Ki|Mi|Gi|Ti|B)?$/.test(size)) {
    throw new Error(`Invalid cacheMaxSize '${size}' (expected e.g. 256Mi, 64Gi)`);
  }
}

/**
 * Read a secret from a file on disk, enforcing that it is not world-readable on POSIX
 * and never accepts inline literal secrets.
 */
export function readSecretFile(filePath, label) {
  if (!filePath || typeof filePath !== "string") {
    throw new Error(`Missing secret file path for ${label}`);
  }
  const resolved = path.resolve(filePath);
  const stat = fs.statSync(resolved);
  if (!stat.isFile()) {
    throw new Error(`Secret path for ${label} is not a regular file: ${resolved}`);
  }
  const mode = stat.mode & 0o777;
  if ((mode & 0o077) !== 0) {
    throw new Error(
      `Refusing to read ${label} secret file with permissive mode 0${mode.toString(8)} (expected 0600 or 0400): ${resolved}`
    );
  }
  const value = fs.readFileSync(resolved, "utf8").replace(/\r?\n$/, "");
  if (!value) {
    throw new Error(`Secret file for ${label} is empty: ${resolved}`);
  }
  return value;
}

/**
 * Render non-secret ClickHouse XML configuration that defines:
 *   - `hot_cold` storage policy (`hot` -> `default` NVMe, `cold` -> `s3_cold_cache` over `s3_cold`)
 *   - `s3_backup` disk + `bind_cold_backup` named collection for credential-free SQL BACKUP/RESTORE
 *   - Zero-copy replication explicitly disabled (`allow_remote_fs_zero_copy_replication=0`)
 *   - Provider-tuned S3 multipart / metadata settings
 *
 * When `credentialBinding` is:
 *   - `"systemd_include"`: uses ClickHouse `incl="..."` preprocessor directives so secrets come
 *     only from `/run/credentials/clickhouse-server.service/cold-volume-secrets.xml` (no plaintext env).
 *   - `"env_ref"`: uses ClickHouse `from_env="..."` directives (no literal values).
 *   - `"runtime_include"`: uses `incl="..."` bound to an ephemeral mounted secrets file path
 *     inside the isolated ClickHouse container (used by local-minio witness).
 */
export function renderClickHouseConfigXml(
  config,
  {
    credentialBinding = "systemd_include",
    includeFromPath = "/run/credentials/clickhouse-server.service/cold-volume-secrets.xml",
    coldEndpointOverride = null,
    backupBaseUrlOverride = null,
    mergeTreeTtlScheduleSeconds = null,
  } = {}
) {
  assertValidCacheSize(config.cacheMaxSize);

  const coldEndpoint = coldEndpointOverride || config.coldEndpoint;
  const backupBaseUrl = (backupBaseUrlOverride || config.backupBaseUrl).replace(/\/+$/, "");
  const backupDiskEndpoint = `${backupBaseUrl}/`;

  const credTags = buildCredentialTags(credentialBinding);
  const includeBlock =
    credentialBinding === "systemd_include" || credentialBinding === "runtime_include"
      ? `    <include_from>${xmlEscape(includeFromPath)}</include_from>\n`
      : "";

  const ttlScheduleBlock =
    typeof mergeTreeTtlScheduleSeconds === "number"
      ? `        <merge_with_ttl_timeout>${mergeTreeTtlScheduleSeconds}</merge_with_ttl_timeout>\n`
      : "";

  return `<?xml version="1.0"?>
<!--
  Bind T0.3.12 cold volume configuration
  Provider: ${xmlEscape(config.providerId)} (${xmlEscape(config.displayName)})
  Kind: ${xmlEscape(config.kind)}
  Jurisdiction: ${xmlEscape(config.jurisdiction)}
  Can select launch provider: ${config.canSelectLaunchProvider}
  Can change §16 pricing: ${config.canChangePricing}
  Credential binding: ${xmlEscape(credentialBinding)} (ZERO inline credentials)
-->
<clickhouse>
${includeBlock}    <merge_tree>
        <!-- §6: ClickHouse zero-copy replication is not used; each replica keeps its own copy. -->
        <allow_remote_fs_zero_copy_replication>0</allow_remote_fs_zero_copy_replication>
${ttlScheduleBlock}    </merge_tree>

    <s3>
        <bind_cold_endpoint>
            <endpoint>${xmlEscape(config.baseEndpoint)}/</endpoint>
            <region>${xmlEscape(config.region)}</region>
            <use_environment_credentials>false</use_environment_credentials>
            <s3_min_upload_part_size>${config.minUploadPartSizeBytes}</s3_min_upload_part_size>
            <s3_max_single_part_upload_size>${config.maxSinglePartUploadSizeBytes}</s3_max_single_part_upload_size>
            <s3_check_objects_after_upload>${config.checkObjectsAfterUpload ? "true" : "false"}</s3_check_objects_after_upload>
        </bind_cold_endpoint>
    </s3>

    <storage_configuration>
        <disks>
            <s3_cold>
                <type>s3</type>
                <endpoint>${xmlEscape(coldEndpoint)}</endpoint>
                <metadata_path>/var/lib/clickhouse/disks/s3_cold/</metadata_path>
                <region>${xmlEscape(config.region)}</region>
                ${credTags.coldAccessKey}
                ${credTags.coldSecretKey}
                <use_environment_credentials>false</use_environment_credentials>
                <skip_access_check>false</skip_access_check>
                <send_metadata>${config.sendMetadata ? "true" : "false"}</send_metadata>
                <support_batch_delete>${config.supportsBatchDelete ? "true" : "false"}</support_batch_delete>
                <s3_min_upload_part_size>${config.minUploadPartSizeBytes}</s3_min_upload_part_size>
                <s3_max_single_part_upload_size>${config.maxSinglePartUploadSizeBytes}</s3_max_single_part_upload_size>
                <s3_check_objects_after_upload>${config.checkObjectsAfterUpload ? "true" : "false"}</s3_check_objects_after_upload>
            </s3_cold>

            <s3_cold_cache>
                <type>cache</type>
                <disk>s3_cold</disk>
                <path>${xmlEscape(config.cachePath)}</path>
                <max_size>${xmlEscape(config.cacheMaxSize)}</max_size>
                <cache_on_write_operations>0</cache_on_write_operations>
            </s3_cold_cache>

            <!-- s3_plain stores portable backup keys directly in S3 with zero local metadata,
                 so any fresh empty ClickHouse 26.3 DR node can RESTORE without shared disk state. -->
            <s3_backup>
                <type>s3_plain</type>
                <endpoint>${xmlEscape(backupDiskEndpoint)}</endpoint>
                <region>${xmlEscape(config.region)}</region>
                ${credTags.backupAccessKey}
                ${credTags.backupSecretKey}
                <use_environment_credentials>false</use_environment_credentials>
                <skip_access_check>false</skip_access_check>
                <send_metadata>${config.sendMetadata ? "true" : "false"}</send_metadata>
                <support_batch_delete>${config.supportsBatchDelete ? "true" : "false"}</support_batch_delete>
                <s3_min_upload_part_size>${config.minUploadPartSizeBytes}</s3_min_upload_part_size>
                <s3_max_single_part_upload_size>${config.maxSinglePartUploadSizeBytes}</s3_max_single_part_upload_size>
                <s3_check_objects_after_upload>${config.checkObjectsAfterUpload ? "true" : "false"}</s3_check_objects_after_upload>
            </s3_backup>
        </disks>

        <policies>
            <hot_cold>
                <volumes>
                    <hot>
                        <disk>default</disk>
                    </hot>
                    <cold>
                        <disk>s3_cold_cache</disk>
                        <prefer_not_to_merge>false</prefer_not_to_merge>
                        <perform_ttl_move_on_insert>0</perform_ttl_move_on_insert>
                    </cold>
                </volumes>
            </hot_cold>
        </policies>
    </storage_configuration>

    <named_collections>
        <bind_cold_backup>
            <url>${xmlEscape(backupBaseUrl)}</url>
            ${credTags.backupAccessKey}
            ${credTags.backupSecretKey}
        </bind_cold_backup>
    </named_collections>

    <backups>
        <allowed_disk>s3_backup</allowed_disk>
        <allowed_path>/var/lib/clickhouse/backups</allowed_path>
    </backups>
</clickhouse>
`;
}

function buildCredentialTags(credentialBinding) {
  if (credentialBinding === "systemd_include" || credentialBinding === "runtime_include") {
    return {
      coldAccessKey: `<access_key_id incl="bind_cold_s3_access_key_id"/>`,
      coldSecretKey: `<secret_access_key incl="bind_cold_s3_secret_access_key"/>`,
      backupAccessKey: `<access_key_id incl="bind_backup_s3_access_key_id"/>`,
      backupSecretKey: `<secret_access_key incl="bind_backup_s3_secret_access_key"/>`,
    };
  }
  if (credentialBinding === "env_ref") {
    return {
      coldAccessKey: `<access_key_id from_env="BIND_COLD_S3_ACCESS_KEY_ID"/>`,
      coldSecretKey: `<secret_access_key from_env="BIND_COLD_S3_SECRET_ACCESS_KEY"/>`,
      backupAccessKey: `<access_key_id from_env="BIND_BACKUP_S3_ACCESS_KEY_ID"/>`,
      backupSecretKey: `<secret_access_key from_env="BIND_BACKUP_S3_SECRET_ACCESS_KEY"/>`,
    };
  }
  throw new Error(
    `Unsupported credentialBinding '${credentialBinding}' (expected systemd_include, runtime_include, or env_ref)`
  );
}

/**
 * Render the separate ClickHouse `<include_from>` secrets file to be placed ONLY in an
 * ephemeral 0700 directory (locally) or systemd credential store (staging/production).
 * Never log or commit the return value of this function.
 */
export function renderRuntimeSecretsIncludeXml({
  coldAccessKeyId,
  coldSecretAccessKey,
  backupAccessKeyId,
  backupSecretAccessKey,
}) {
  if (!coldAccessKeyId || !coldSecretAccessKey) {
    throw new Error("Cold S3 credentials are required for runtime secrets include XML");
  }
  const bAccess = backupAccessKeyId || coldAccessKeyId;
  const bSecret = backupSecretAccessKey || coldSecretAccessKey;
  return `<?xml version="1.0"?>
<clickhouse>
    <bind_cold_s3_access_key_id>${xmlEscape(coldAccessKeyId)}</bind_cold_s3_access_key_id>
    <bind_cold_s3_secret_access_key>${xmlEscape(coldSecretAccessKey)}</bind_cold_s3_secret_access_key>
    <bind_backup_s3_access_key_id>${xmlEscape(bAccess)}</bind_backup_s3_access_key_id>
    <bind_backup_s3_secret_access_key>${xmlEscape(bSecret)}</bind_backup_s3_secret_access_key>
</clickhouse>
`;
}

/**
 * Render `events.sql` template with table name, engine, and optional settings.
 */
export function renderEventsDdl(sqlTemplate, { tableName = "default.events", engine = "MergeTree", extraSettings = "" } = {}) {
  const safeTable = tableName.trim();
  if (!/^[a-zA-Z_][a-zA-Z0-9_]*(\.[a-zA-Z_][a-zA-Z0-9_]*)?$/.test(safeTable)) {
    throw new Error(`Invalid tableName '${tableName}'`);
  }
  const safeEngine = engine.trim();
  if (!/^(MergeTree|ReplicatedMergeTree(\([^)]*\))?)$/.test(safeEngine)) {
    throw new Error(`Invalid engine '${engine}'`);
  }
  const formattedExtra = extraSettings
    ? extraSettings.trim().startsWith(",")
      ? extraSettings
      : `, ${extraSettings.trim()}`
    : "";

  return sqlTemplate
    .replaceAll("{{TABLE_NAME}}", safeTable)
    .replaceAll("{{ENGINE}}", safeEngine)
    .replaceAll("{{EXTRA_SETTINGS}}", formattedExtra);
}
