#!/usr/bin/env node
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';

import {
  DEFAULT_CLICKHOUSE_IMAGE,
  DEFAULT_MINIO_IMAGE,
  PINNED_CLICKHOUSE_LINE,
  generateRunId,
  parseCliArgs,
  renderBackupSql,
  renderClickHouseServerConfigXml,
  renderClickHouseUsersConfigXml,
  resolveTargetConfig,
} from './config.mjs';
import { renderMarkdownReport, runBackupGate } from './harness.mjs';

const HELP_TEXT = `Bind ClickHouse Backup Gate Harness (T0.3.9, §15 / §21)

Usage:
  node evals/gates/backup/run.mjs [options]

Options:
  --target <minio|r2|ovh|s3>   S3 target backend (default: minio)
  --scale <smoke|standard|multi-gb>
                               Dataset scale preset (default: standard)
  --database <name>            ClickHouse database name (default: bind_backup_gate)
  --clickhouse-image <image>   Pinned ${PINNED_CLICKHOUSE_LINE} LTS image (default: ${DEFAULT_CLICKHOUSE_IMAGE})
  --minio-image <image>        Local MinIO image (default: pinned multi-arch Chainguard digest)
  --logs-phase1 <N>            Override Phase 1 logs row count
  --events-phase1 <N>          Override Phase 1 events row count
  --logs-phase2 <N>            Override Phase 2 incremental logs row count
  --events-phase2 <N>          Override Phase 2 incremental events row count
  --payload-bytes <N>          Override deterministic log body payload bytes
  --dry-run                    Validate target config and print redacted execution plan only
  --allow-local-run            Required before executing the disposable gate on a local Docker socket
  --allow-remote-write         Required safety guard before writing to r2, ovh, or s3 targets
  --write-report <path>        Create new Markdown evidence file (never overwrite an existing report)
  --write-json <path>          Create new structured JSON evidence file (never overwrite)
  --keep-on-fail               Keep disposable Docker containers on failure for debugging
  -h, --help                   Show this help text
`;

async function main() {
  const args = parseCliArgs(process.argv.slice(2));
  if (args.help) {
    process.stdout.write(HELP_TEXT);
    return;
  }

  const runId = generateRunId();
  const safeRunTag = runId.toLowerCase().replace(/[^a-z0-9-]/g, '');
  const minioContainerName = `bind-backup-minio-${safeRunTag}`;
  const resolved = resolveTargetConfig({
    target: args.target,
    runId,
    minioContainerName,
  });

  if (args.dryRun) {
    const sqlOps = renderBackupSql(args.database);
    const preview = {
      mode: 'dry-run',
      runId,
      target: args.target,
      configReady: resolved.ok,
      missingEnv: resolved.missingEnv,
      errors: resolved.errors,
      localRunFlagPresent: args.allowLocalRun,
      remoteWriteFlagPresent: args.allowRemoteWrite,
      clickhouseImage: args.clickhouseImage,
      minioImage: args.target === 'minio' ? args.minioImage : null,
      database: args.database,
      workload: args.workload,
      endpoint: resolved.config.endpointDisplay,
      bucket: resolved.config.bucket || `<${args.target.toUpperCase()}_BUCKET>`,
      prefix: resolved.config.prefix,
      region: resolved.config.region,
      sql: sqlOps,
      clickhouseServerConfigXmlRedacted: renderClickHouseServerConfigXml(resolved.config, {
        redact: true,
      }),
      clickhouseUsersConfigXml: renderClickHouseUsersConfigXml(resolved.config),
    };
    process.stdout.write(`${JSON.stringify(preview, null, 2)}\n`);
    if (!resolved.ok) {
      process.exitCode = 2;
    }
    return;
  }

  if (!resolved.ok) {
    process.stderr.write(`[backup-gate] Cannot run against target "${args.target}":\n`);
    for (const err of resolved.errors) {
      process.stderr.write(`  - ${err}\n`);
    }
    process.stderr.write(
      `[backup-gate] No remote requests were made. Use --target minio --allow-local-run for disposable local verification, or configure env vars per evals/gates/backup/.env.example.\n`,
    );
    process.exitCode = 2;
    return;
  }

  if (resolved.config.isRemote && !args.allowRemoteWrite) {
    process.stderr.write(
      `[backup-gate] Refusing to write to live remote target "${args.target}" (${resolved.config.endpointDisplay}/${resolved.config.bucket}/${resolved.config.prefix}) without --allow-remote-write.\n`,
    );
    process.stderr.write(
      `[backup-gate] Pass --dry-run to inspect the redacted plan, or pass --allow-remote-write when intentionally running the live gate.\n`,
    );
    process.exitCode = 2;
    return;
  }

  if (!args.allowLocalRun) {
    process.stderr.write('[backup-gate] Refusing to execute Docker without --allow-local-run. No Docker or S3 requests were made. Use --dry-run for preflight.\n');
    process.exitCode = 2;
    return;
  }

  const paths = [args.writeReport, args.writeJson].filter(Boolean).map((output) => path.resolve(output));
  if (new Set(paths).size !== paths.length) throw new Error('Report and JSON evidence paths must be distinct.');
  for (const output of paths) {
    try {
      await fs.lstat(output);
      throw new Error(`Refusing to overwrite existing evidence: ${output}`);
    } catch (err) {
      if (err.code !== 'ENOENT') throw err;
    }
  }
  // JSON quoting makes whitespace in paths and arguments unambiguous.
  const commandDisplay = `node evals/gates/backup/run.mjs ${process.argv.slice(2).map((arg) => JSON.stringify(arg)).join(' ')}`.trim();

  const result = await runBackupGate({
    runId,
    database: args.database,
    clickhouseImage: args.clickhouseImage,
    minioImage: args.minioImage,
    workload: args.workload,
    targetConfig: resolved.config,
    commandDisplay,
    allowLocalRun: args.allowLocalRun,
    allowRemoteWrite: args.allowRemoteWrite,
    keepOnFail: args.keepOnFail,
  });

  const json = `${JSON.stringify(result, null, 2)}\n`;
  const jsonSha256 = crypto.createHash('sha256').update(json).digest('hex');
  const markdown = renderMarkdownReport(result, { jsonSha256 });

  // The preflight check avoids wasted work; exclusive writes also prevent a
  // concurrent process from overwriting an already recorded observation.
  if (args.writeJson) {
    const jsonPath = path.resolve(args.writeJson);
    await fs.mkdir(path.dirname(jsonPath), { recursive: true });
    await fs.writeFile(jsonPath, json, { encoding: 'utf8', flag: 'wx', mode: 0o600 });
    process.stderr.write(`[backup-gate] Created JSON artifact ${args.writeJson} (sha256=${jsonSha256})\n`);
  }
  if (args.writeReport) {
    const reportPath = path.resolve(args.writeReport);
    await fs.mkdir(path.dirname(reportPath), { recursive: true });
    await fs.writeFile(reportPath, markdown, { encoding: 'utf8', flag: 'wx', mode: 0o600 });
    process.stderr.write(`[backup-gate] Created Markdown report ${args.writeReport}\n`);
  }
  process.stderr.write(`[backup-gate] Completed UTC ${result.completedAtUtc}; ${result.verdict.summaryLine}; cleanup confirmed; JSON sha256=${jsonSha256}\n`);
  process.stdout.write(json);

}

main().catch((err) => {
  process.stderr.write(`[backup-gate] FAIL: ${err.message}\n`);
  process.exit(1);
});
