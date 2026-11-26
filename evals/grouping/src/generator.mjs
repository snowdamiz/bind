// Deterministic benchmark generator following docs/plan/17-testing-evaluation.md (T2.6.3).
//
// Steps from section 17:
//   1. Read CallSite JSON pinned at a commit SHA.
//   2. Pick a value generator per hole from CallSite evidence; cover all 11 hole classes
//      and multi-token free text; 2% of eligible values contain the next literal.
//   3. Render every line in four conditions: sdk, otel, text, mined.
//   4. Render text and mined bodies through three formatter profiles:
//      bare, pino_json, timestamp_level.
//   5. Give templates a Zipf-distributed volume.
//   6. Write the lines, the seed, and a manifest with template, call site, and field values.

import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createPrng, fnv1a64Hex } from "./prng.mjs";
import { extractLiteralParts } from "./callsite.mjs";
import {
  deriveFieldName,
  generateHoleValue,
  inferHoleClass,
} from "./hole-generators.mjs";
import {
  buildProfileTemplate,
  formatBody,
  renderBareMessage,
  severityInfo,
} from "./formatters.mjs";
import { CONDITIONS, FORMATTER_PROFILES } from "./targets.mjs";

export const GENERATOR_VERSION = "1.0.0";
// Deterministic fixed reference epoch (2026-11-26T00:00:00.000Z).
const BASE_EPOCH_MS = Date.UTC(2026, 10, 26, 0, 0, 0, 0);

const VALID_CONDITIONS = new Set(CONDITIONS);
const VALID_PROFILES = new Set(FORMATTER_PROFILES);

/**
 * Allocate `totalLines` across `count` items following a Zipf(s) distribution
 * using Hamilton's largest-remainder method so totals are exact and deterministic.
 * When `totalLines >= count`, every item receives at least 1 line so all ground-truth
 * templates appear in the generated corpus.
 *
 * @param {number} count
 * @param {number} totalLines
 * @param {number} zipfExponent
 * @returns {number[]} counts ordered by rank 1..count
 */
export function allocateZipfCounts(count, totalLines, zipfExponent = 1.0) {
  if (!Number.isInteger(count) || count < 1) {
    throw new RangeError(`Template count must be a positive integer, got ${count}`);
  }
  if (!Number.isInteger(totalLines) || totalLines < 1) {
    throw new RangeError(`totalLines must be a positive integer, got ${totalLines}`);
  }
  if (!Number.isFinite(zipfExponent) || zipfExponent < 0) {
    throw new RangeError(`zipfExponent must be >= 0, got ${zipfExponent}`);
  }

  const weights = [];
  let weightSum = 0;
  for (let rank = 1; rank <= count; rank++) {
    const w = 1 / Math.pow(rank, zipfExponent);
    weights.push(w);
    weightSum += w;
  }

  const baseCounts = new Array(count).fill(0);
  let remaining = totalLines;

  if (totalLines >= count) {
    baseCounts.fill(1);
    remaining = totalLines - count;
  }

  const quotas = weights.map((w) => (w / weightSum) * remaining);
  const floors = quotas.map((q) => Math.floor(q));
  let allocated = 0;
  for (let i = 0; i < count; i++) {
    baseCounts[i] += floors[i];
    allocated += floors[i];
  }

  const leftover = remaining - allocated;
  if (leftover > 0) {
    const order = quotas
      .map((q, idx) => ({ idx, rem: q - floors[idx] }))
      .sort((a, b) => b.rem - a.rem || a.idx - b.idx);
    for (let i = 0; i < leftover; i++) {
      baseCounts[order[i].idx] += 1;
    }
  }

  return baseCounts;
}

/**
 * Determine the next literal segment following hole index `segIdx` in a skeleton, if any.
 * @param {Array<{lit: string} | {hole: number}>} skeleton
 * @param {number} segIdx
 * @returns {string | null}
 */
function nextLiteralAfter(skeleton, segIdx) {
  const next = skeleton[segIdx + 1];
  if (next && "lit" in next && next.lit.length > 0) {
    return next.lit;
  }
  return null;
}

/**
 * Build deterministic template groups from non-opaque CallSites.
 * Per section 4 ("Identical skeletons at several call sites produce one Template"),
 * call sites that emit identical ground-truth templates under the chosen profile share
 * one ground-truth `template_id` while retaining their individual `site_id` in the manifest.
 *
 * @param {object[]} callsites
 * @param {"bare" | "pino_json" | "timestamp_level"} profile
 * @param {object} hostMeta
 */
function prepareTemplateEntries(callsites, profile, hostMeta) {
  const active = [];
  let skippedOpaque = 0;

  for (const cs of callsites) {
    if (cs.completeness === "opaque") {
      skippedOpaque += 1;
      continue;
    }

    const groundTruthTemplate = buildProfileTemplate(cs, profile, hostMeta);
    const template_id = `tpl_${fnv1a64Hex(`${profile}\0${groundTruthTemplate}`)}`;

    const holesByNum = new Map(cs.holes.map((h) => [h.n, h]));
    const usedNames = new Set();
    const holeSpecs = [];

    for (let segIdx = 0; segIdx < cs.skeleton.length; segIdx++) {
      const seg = cs.skeleton[segIdx];
      if (!("hole" in seg)) continue;
      const hole = holesByNum.get(seg.hole);
      const nextLit = nextLiteralAfter(cs.skeleton, segIdx);
      const holeClass = inferHoleClass(hole, nextLit !== null);
      const fieldName = deriveFieldName(hole, usedNames);
      holeSpecs.push({
        n: hole.n,
        hole,
        holeClass,
        fieldName,
        nextLit,
      });
    }

    active.push({
      callsite: cs,
      template_id,
      groundTruthTemplate,
      holeSpecs,
    });
  }

  return { active, skippedOpaque };
}

/**
 * Generate a complete deterministic benchmark dataset in memory.
 *
 * @param {object} options
 * @param {object[]} options.callsites - validated CallSite objects
 * @param {Array<{repo_id: string, commit_sha: string}>} [options.repos]
 * @param {string | number} [options.seed="bind-eval-v1"]
 * @param {string | number} [options.shuffleSeed] - optional separate arrival-order shuffle seed
 * @param {"sdk" | "otel" | "text" | "mined"} [options.condition="mined"]
 * @param {"bare" | "pino_json" | "timestamp_level"} [options.profile="bare"]
 * @param {number} [options.totalLines=1000]
 * @param {number} [options.zipfExponent=1.0]
 * @param {number} [options.nextLiteralRate=0.02]
 * @param {string} [options.projectId="proj_bench"]
 * @param {string} [options.env="bench"]
 * @param {boolean} [options.preserveTemplateOrder=false] - if true, Zipf rank follows input order
 * @returns {{ meta: object, records: object[], manifest: object[], templates: object[] }}
 */
export function generateBenchmark({
  callsites,
  repos = [],
  seed = "bind-eval-v1",
  shuffleSeed,
  condition = "mined",
  profile = "bare",
  totalLines = 1000,
  zipfExponent = 1.0,
  nextLiteralRate = 0.02,
  projectId = "proj_bench",
  env = "bench",
  preserveTemplateOrder = false,
}) {
  if (!VALID_CONDITIONS.has(condition)) {
    throw new Error(
      `Invalid condition ${JSON.stringify(condition)}; expected one of ${CONDITIONS.join(", ")}`
    );
  }
  if (!VALID_PROFILES.has(profile)) {
    throw new Error(
      `Invalid profile ${JSON.stringify(profile)}; expected one of ${FORMATTER_PROFILES.join(", ")}`
    );
  }
  if ((condition === "sdk" || condition === "otel") && profile !== "bare") {
    throw new Error(
      `Formatter profile ${JSON.stringify(profile)} applies only to text and mined conditions (section 17); sdk and otel use bare`
    );
  }
  if (!Array.isArray(callsites) || callsites.length === 0) {
    throw new Error("callsites must be a non-empty array");
  }
  if (
    !Number.isFinite(nextLiteralRate) ||
    nextLiteralRate < 0 ||
    nextLiteralRate > 1
  ) {
    throw new RangeError(`nextLiteralRate must be in [0, 1], got ${nextLiteralRate}`);
  }

  const effectiveShuffleSeed = shuffleSeed ?? seed;
  const hostMeta = { pid: 4201, hostname: "bind-bench-01" };

  const { active, skippedOpaque } = prepareTemplateEntries(
    callsites,
    profile,
    hostMeta
  );
  if (active.length === 0) {
    throw new Error("No non-opaque CallSites available to generate benchmark lines");
  }

  const contentPrng = createPrng(seed);
  const rankPrng = contentPrng.fork("zipf-rank");
  const rankedEntries = preserveTemplateOrder
    ? active.slice()
    : rankPrng.shuffle(active);

  const counts = allocateZipfCounts(rankedEntries.length, totalLines, zipfExponent);

  // Generate raw items deterministically per callsite using contentPrng so that
  // varying shuffleSeed replays the exact same set of messages in a different arrival order.
  const preShuffled = [];
  const templateSummaryMap = new Map();

  for (let rankIdx = 0; rankIdx < rankedEntries.length; rankIdx++) {
    const entry = rankedEntries[rankIdx];
    const lineCount = counts[rankIdx];
    const cs = entry.callsite;
    const itemPrng = contentPrng.fork(`site:${cs.site_id}:${rankIdx}`);

    if (!templateSummaryMap.has(entry.template_id)) {
      templateSummaryMap.set(entry.template_id, {
        template_id: entry.template_id,
        ground_truth_template: entry.groundTruthTemplate,
        site_ids: [],
        hole_classes: entry.holeSpecs.map((hs) => ({
          n: hs.n,
          field: hs.fieldName,
          class: hs.holeClass,
          expr: hs.hole.expr,
        })),
        zipf_ranks: [],
        line_count: 0,
      });
    }
    const summary = templateSummaryMap.get(entry.template_id);
    if (!summary.site_ids.includes(cs.site_id)) {
      summary.site_ids.push(cs.site_id);
    }
    summary.zipf_ranks.push(rankIdx + 1);
    summary.line_count += lineCount;

    for (let k = 0; k < lineCount; k++) {
      const holeValuesByNum = new Map();
      const fields = {};
      const sdkArgs = [];
      let injectedNextLiteral = false;

      for (const hs of entry.holeSpecs) {
        const hv = generateHoleValue({
          holeClass: hs.holeClass,
          hole: hs.hole,
          nextLit: hs.nextLit,
          nextLiteralRate,
          baseEpochMs: BASE_EPOCH_MS + k * 1000,
          prng: itemPrng,
        });
        holeValuesByNum.set(hs.n, hv);
        sdkArgs.push(hv.value);
        if (hv.injected_next_literal) {
          injectedNextLiteral = true;
        }
        fields[hs.fieldName] = {
          raw: hv.raw,
          value: hv.value,
          class: hv.class,
          hole: hs.n,
          expr: hs.hole.expr,
        };
      }

      const payloadValues = {};
      for (const pk of cs.payload_keys ?? []) {
        const pkClass = inferHoleClass(
          {
            n: 0,
            expr: pk.expr,
            name_hint: pk.key,
            type_hint: pk.type_hint,
            class_hint: null,
            origin: "interpolation",
            privacy: null,
          },
          false
        );
        const hv = generateHoleValue({
          holeClass: pkClass,
          hole: { name_hint: pk.key, expr: pk.expr, type_hint: pk.type_hint },
          nextLit: null,
          nextLiteralRate: 0,
          baseEpochMs: BASE_EPOCH_MS + k * 1000,
          prng: itemPrng,
        });
        payloadValues[pk.key] = hv.value;
        if (!Object.prototype.hasOwnProperty.call(fields, pk.key)) {
          fields[pk.key] = {
            raw: hv.raw,
            value: hv.value,
            class: hv.class,
            payload_key: pk.key,
            expr: pk.expr,
          };
        }
      }

      const { message, messageTemplate, tokens } = renderBareMessage(
        cs.skeleton,
        holeValuesByNum
      );

      preShuffled.push({
        entry,
        message,
        messageTemplate,
        tokens,
        fields,
        sdkArgs,
        payloadValues,
        injectedNextLiteral,
      });
    }
  }

  // Deterministically shuffle arrival order using shuffleSeed.
  const shufflePrng = createPrng(effectiveShuffleSeed).fork("arrival-order");
  const ordered = shufflePrng.shuffle(preShuffled);

  const records = [];
  const manifest = [];
  let cursorMs = BASE_EPOCH_MS;

  for (let lineId = 0; lineId < ordered.length; lineId++) {
    const item = ordered[lineId];
    const cs = item.entry.callsite;
    // Advance monotonic synthetic event timestamp by 1..50 ms.
    cursorMs += shufflePrng.int(1, 50);
    const tsNs = cursorMs * 1_000_000;
    const observedTsNs = tsNs + 1_000_000;
    const sev = severityInfo(cs.level);

    const { body, groundTruthTemplate } = formatBody({
      profile,
      callsite: cs,
      message: item.message,
      epochMs: cursorMs,
      payloadValues: item.payloadValues,
      hostMeta,
    });

    const record = {
      project_id: projectId,
      env,
      service: cs.service ?? "default",
      release: cs.commit_sha,
      ts: tsNs,
      observed_ts: observedTsNs,
      severity: sev.severity,
      body,
      attrs: {},
    };

    if (condition === "sdk") {
      record.tpl = {
        strings: extractLiteralParts(cs.skeleton),
        args: item.sdkArgs,
      };
      record.callsite = {
        file: cs.path,
        line: cs.line,
        column: cs.column,
        function: cs.symbol,
      };
    } else if (condition === "otel") {
      record.attrs = {
        "code.file.path": cs.path,
        "code.line.number": String(cs.line),
      };
    }

    records.push(record);

    manifest.push({
      line_id: lineId,
      template_id: item.entry.template_id,
      site_id: cs.site_id,
      repo_id: cs.repo_id,
      commit_sha: cs.commit_sha,
      service: cs.service ?? "default",
      path: cs.path,
      line: cs.line,
      symbol: cs.symbol,
      language: cs.language,
      logger: cs.logger,
      condition,
      profile,
      index_available: condition !== "mined",
      ground_truth_template: groundTruthTemplate,
      message_template: item.messageTemplate,
      tokens: item.tokens,
      fields: item.fields,
      injected_next_literal: item.injectedNextLiteral,
    });
  }

  const resolvedRepos =
    repos.length > 0
      ? repos
      : Array.from(
          new Map(
            callsites.map((cs) => [
              `${cs.repo_id}@${cs.commit_sha}`,
              { repo_id: cs.repo_id, commit_sha: cs.commit_sha },
            ])
          ).values()
        );

  const templates = Array.from(templateSummaryMap.values()).sort(
    (a, b) => b.line_count - a.line_count || a.template_id.localeCompare(b.template_id)
  );

  const meta = {
    generator_version: GENERATOR_VERSION,
    seed: String(seed),
    shuffle_seed: String(effectiveShuffleSeed),
    condition,
    profile,
    index_available: condition !== "mined",
    total_lines: records.length,
    callsite_count: active.length,
    skipped_opaque_count: skippedOpaque,
    template_count: templates.length,
    zipf_exponent: zipfExponent,
    next_literal_rate: nextLiteralRate,
    repos: resolvedRepos,
  };

  return { meta, records, manifest, templates };
}

/**
 * Write generated benchmark artifacts to an output directory:
 *   - meta.json
 *   - records.ndjson
 *   - manifest.ndjson
 *   - templates.json
 *
 * @param {string} outDir
 * @param {{ meta: object, records: object[], manifest: object[], templates: object[] }} dataset
 * @returns {{ metaPath: string, recordsPath: string, manifestPath: string, templatesPath: string }}
 */
export function writeBenchmark(outDir, dataset) {
  mkdirSync(outDir, { recursive: true });

  const metaPath = join(outDir, "meta.json");
  const recordsPath = join(outDir, "records.ndjson");
  const manifestPath = join(outDir, "manifest.ndjson");
  const templatesPath = join(outDir, "templates.json");

  writeFileSync(metaPath, JSON.stringify(dataset.meta, null, 2) + "\n", "utf8");
  writeFileSync(
    recordsPath,
    dataset.records.map((r) => JSON.stringify(r)).join("\n") + "\n",
    "utf8"
  );
  writeFileSync(
    manifestPath,
    dataset.manifest.map((m) => JSON.stringify(m)).join("\n") + "\n",
    "utf8"
  );
  writeFileSync(
    templatesPath,
    JSON.stringify(dataset.templates, null, 2) + "\n",
    "utf8"
  );

  return { metaPath, recordsPath, manifestPath, templatesPath };
}
