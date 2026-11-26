// Loghub-2.0 grouping and parsing scorer following docs/plan/17-testing-evaluation.md
// and .audit/research/prior-art-and-benchmarks.md (Jiang et al., ISSTA 2024, section 4.2).
import { readFileSync } from "node:fs";

const WILDCARD = "<*>";

/**
 * Load an NDJSON file into an array of parsed objects.
 * @param {string} filePath
 * @returns {object[]}
 */
export function loadNdjson(filePath) {
  const raw = readFileSync(filePath, "utf8");
  const lines = raw.split(/\r?\n/);
  const out = [];
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    if (!line) continue;
    try {
      out.push(JSON.parse(line));
    } catch (err) {
      throw new Error(`${filePath}:${i + 1}: invalid JSON (${err.message})`);
    }
  }
  return out;
}

/**
 * Normalize a template string for token-for-token comparison.
 *   1. Trim leading/trailing whitespace and split on whitespace runs.
 *   2. Collapse adjacent `<*><*>` within a token to `<*>`.
 *   3. When `collapseConsecutiveWildcards` is true (Loghub-2.0 default),
 *      collapse consecutive `<*>` tokens (`<*> <*> ...`) to a single `<*>`.
 *
 * @param {string} template
 * @param {{ collapseConsecutiveWildcards?: boolean }} [options]
 * @returns {string}
 */
export function normalizeTemplate(
  template,
  { collapseConsecutiveWildcards = true } = {}
) {
  if (typeof template !== "string") {
    throw new TypeError(`Template must be a string, got ${typeof template}`);
  }
  const rawTokens = template.trim().split(/\s+/).filter(Boolean);
  const tokens = [];
  for (let tok of rawTokens) {
    // Collapse adjacent wildcards inside a single token, e.g. "<*><*>" -> "<*>".
    tok = tok.replace(/(?:<\*>)+/g, WILDCARD);
    if (
      collapseConsecutiveWildcards &&
      tok === WILDCARD &&
      tokens.length > 0 &&
      tokens[tokens.length - 1] === WILDCARD
    ) {
      continue;
    }
    tokens.push(tok);
  }
  return tokens.join(" ");
}

/**
 * Check whether a predicted template equals a ground-truth template token-for-token.
 * @param {string} predictedTemplate
 * @param {string} groundTruthTemplate
 * @param {{ collapseConsecutiveWildcards?: boolean }} [options]
 * @returns {boolean}
 */
export function templatesEqual(
  predictedTemplate,
  groundTruthTemplate,
  options = {}
) {
  return (
    normalizeTemplate(predictedTemplate, options) ===
    normalizeTemplate(groundTruthTemplate, options)
  );
}

/**
 * Compute F1 from exact counts (harmonic mean of count/np and count/ng).
 * Uses the algebraically identical single-division form (2 * count) / (np + ng)
 * to avoid intermediate IEEE-754 double rounding drift.
 * @param {number} count
 * @param {number} np
 * @param {number} ng
 * @returns {number}
 */
function f1FromCounts(count, np, ng) {
  if (count === 0 || np === 0 || ng === 0) return 0;
  return (2 * count) / (np + ng);
}

/**
 * Score predicted groupings and templates against a benchmark manifest.
 *
 * Manifest entry shape:
 *   { line_id: number, template_id: string, ground_truth_template: string }
 *
 * Prediction entry shape:
 *   { line_id: number, cluster_id: string | number, template: string }
 *
 * Metrics (section 17 & Loghub-2.0):
 *   - GA: share of lines whose predicted group equals the ground-truth group of the line's template
 *   - PA: share of lines where every static and dynamic token is identified correctly
 *   - PGA = Nc / Np, RGA = Nc / Ng, FGA = harmonicMean(PGA, RGA) = 2 * Nc / (Np + Ng)
 *   - PTA = NcHat / Np, RTA = NcHat / Ng, FTA = harmonicMean(PTA, RTA) = 2 * NcHat / (Np + Ng)
 *   - jobs_per_template: mean distinct predicted clusters per ground-truth template (splits)
 *   - templates_per_cluster: mean distinct ground-truth templates per predicted cluster (merges)
 *
 * @param {object[]} manifest
 * @param {object[]} predictions
 * @param {{ collapseConsecutiveWildcards?: boolean, includeBreakdown?: boolean }} [options]
 */
export function scoreGrouping(
  manifest,
  predictions,
  { collapseConsecutiveWildcards = true, includeBreakdown = false } = {}
) {
  if (!Array.isArray(manifest)) {
    throw new TypeError("manifest must be an array");
  }
  if (!Array.isArray(predictions)) {
    throw new TypeError("predictions must be an array");
  }

  const normOpts = { collapseConsecutiveWildcards };
  const totalLines = manifest.length;

  if (totalLines === 0) {
    if (predictions.length > 0) {
      throw new Error(
        `Manifest is empty but received ${predictions.length} predictions`
      );
    }
    return {
      total_lines: 0,
      ng: 0,
      np: 0,
      nc: 0,
      nc_template: 0,
      ga: 0,
      pa: 0,
      pga: 0,
      rga: 0,
      fga: 0,
      pta: 0,
      rta: 0,
      fta: 0,
      jobs_per_template: 0,
      templates_per_cluster: 0,
      split_templates: 0,
      merged_clusters: 0,
      collapse_consecutive_wildcards: collapseConsecutiveWildcards,
    };
  }

  // Index manifest by line_id and build ground-truth groups.
  const manifestByLineId = new Map();
  const gtGroupSize = new Map(); // template_id -> count of lines
  const gtGroupTemplate = new Map(); // template_id -> normalized gt template
  const gtClustersTouched = new Map(); // template_id -> Set<cluster_id>

  for (let i = 0; i < manifest.length; i++) {
    const m = manifest[i];
    if (!Number.isInteger(m.line_id)) {
      throw new Error(`manifest[${i}]: missing integer line_id`);
    }
    if (manifestByLineId.has(m.line_id)) {
      throw new Error(`manifest: duplicate line_id ${m.line_id}`);
    }
    if (typeof m.template_id !== "string" || m.template_id.length === 0) {
      throw new Error(`manifest[${i}]: missing non-empty template_id`);
    }
    if (typeof m.ground_truth_template !== "string") {
      throw new Error(`manifest[${i}]: missing string ground_truth_template`);
    }

    const normGt = normalizeTemplate(m.ground_truth_template, normOpts);
    manifestByLineId.set(m.line_id, {
      template_id: m.template_id,
      norm_gt: normGt,
    });
    gtGroupSize.set(m.template_id, (gtGroupSize.get(m.template_id) ?? 0) + 1);
    if (!gtGroupTemplate.has(m.template_id)) {
      gtGroupTemplate.set(m.template_id, normGt);
      gtClustersTouched.set(m.template_id, new Set());
    }
  }

  // Validate predictions and build predicted clusters.
  const seenPredLineIds = new Set();
  const predClusters = new Map(); // cluster_id -> { size, gtIds: Set, allTemplatesMatchGt: boolean, firstGtId: string }
  let paMatches = 0;

  for (let i = 0; i < predictions.length; i++) {
    const p = predictions[i];
    if (!Number.isInteger(p.line_id)) {
      throw new Error(`predictions[${i}]: missing integer line_id`);
    }
    if (!manifestByLineId.has(p.line_id)) {
      throw new Error(`predictions[${i}]: unknown line_id ${p.line_id}`);
    }
    if (seenPredLineIds.has(p.line_id)) {
      throw new Error(`predictions: duplicate line_id ${p.line_id}`);
    }
    if (
      p.cluster_id === undefined ||
      p.cluster_id === null ||
      String(p.cluster_id).length === 0
    ) {
      throw new Error(`predictions[${i}]: missing cluster_id`);
    }
    if (typeof p.template !== "string") {
      throw new Error(`predictions[${i}]: missing string template`);
    }

    seenPredLineIds.add(p.line_id);
    const cid = String(p.cluster_id);
    const gt = manifestByLineId.get(p.line_id);
    const normPred = normalizeTemplate(p.template, normOpts);
    const lineTemplateMatches = normPred === gt.norm_gt;

    if (lineTemplateMatches) {
      paMatches += 1;
    }

    gtClustersTouched.get(gt.template_id).add(cid);

    let cluster = predClusters.get(cid);
    if (!cluster) {
      cluster = {
        size: 0,
        gtIds: new Set(),
        allTemplatesMatchGt: true,
        firstGtId: gt.template_id,
      };
      predClusters.set(cid, cluster);
    }
    cluster.size += 1;
    cluster.gtIds.add(gt.template_id);
    if (!lineTemplateMatches) {
      cluster.allTemplatesMatchGt = false;
    }
  }

  if (seenPredLineIds.size !== totalLines) {
    const missing = totalLines - seenPredLineIds.size;
    throw new Error(
      `predictions: missing ${missing} line_id(s) present in manifest (expected ${totalLines}, got ${seenPredLineIds.size})`
    );
  }

  const ng = gtGroupSize.size;
  const np = predClusters.size;

  let nc = 0;
  let ncTemplate = 0;
  let gaMatchedLines = 0;
  let mergedClusters = 0;
  let sumTemplatesPerCluster = 0;

  for (const cluster of predClusters.values()) {
    const distinctGt = cluster.gtIds.size;
    sumTemplatesPerCluster += distinctGt;
    if (distinctGt > 1) {
      mergedClusters += 1;
    }

    // Exact partition equality: cluster contains lines from exactly one ground-truth template
    // and its size equals that ground-truth template's total line count.
    if (distinctGt === 1 && cluster.size === gtGroupSize.get(cluster.firstGtId)) {
      nc += 1;
      gaMatchedLines += cluster.size;
      if (cluster.allTemplatesMatchGt) {
        ncTemplate += 1;
      }
    }
  }

  let splitTemplates = 0;
  let sumClustersPerTemplate = 0;
  const perTemplate = [];

  for (const [templateId, clusters] of gtClustersTouched.entries()) {
    const clusterCount = clusters.size;
    sumClustersPerTemplate += clusterCount;
    if (clusterCount > 1) {
      splitTemplates += 1;
    }
    if (includeBreakdown) {
      const size = gtGroupSize.get(templateId);
      let exactGroup = false;
      let exactTemplate = false;
      if (clusterCount === 1) {
        const [onlyCid] = clusters;
        const c = predClusters.get(onlyCid);
        if (c.gtIds.size === 1 && c.size === size) {
          exactGroup = true;
          exactTemplate = c.allTemplatesMatchGt;
        }
      }
      perTemplate.push({
        template_id: templateId,
        ground_truth_template: gtGroupTemplate.get(templateId),
        line_count: size,
        predicted_clusters: clusterCount,
        exact_group: exactGroup,
        exact_template: exactTemplate,
      });
    }
  }

  const ga = gaMatchedLines / totalLines;
  const pa = paMatches / totalLines;
  const pga = np === 0 ? 0 : nc / np;
  const rga = ng === 0 ? 0 : nc / ng;
  const fga = f1FromCounts(nc, np, ng);
  const pta = np === 0 ? 0 : ncTemplate / np;
  const rta = ng === 0 ? 0 : ncTemplate / ng;
  const fta = f1FromCounts(ncTemplate, np, ng);
  const jobsPerTemplate = ng === 0 ? 0 : sumClustersPerTemplate / ng;
  const templatesPerCluster = np === 0 ? 0 : sumTemplatesPerCluster / np;

  const result = {
    total_lines: totalLines,
    ng,
    np,
    nc,
    nc_template: ncTemplate,
    ga,
    pa,
    pga,
    rga,
    fga,
    pta,
    rta,
    fta,
    jobs_per_template: jobsPerTemplate,
    templates_per_cluster: templatesPerCluster,
    split_templates: splitTemplates,
    merged_clusters: mergedClusters,
    collapse_consecutive_wildcards: collapseConsecutiveWildcards,
  };

  if (includeBreakdown) {
    result.per_template = perTemplate;
  }

  return result;
}

/**
 * Compute median, min, max, range, and mean over an array of numbers.
 * @param {number[]} values
 */
function summarizeSeries(values) {
  const sorted = values.slice().sort((a, b) => a - b);
  const n = sorted.length;
  const mid = Math.floor(n / 2);
  const median =
    n % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
  const min = sorted[0];
  const max = sorted[n - 1];
  const mean = sorted.reduce((acc, v) => acc + v, 0) / n;
  return { median, min, max, range: max - min, mean };
}

/**
 * Aggregate score reports across multiple arrival-order shuffles (section 17: 5 shuffles, median + range).
 * @param {object[]} reports
 */
export function aggregateShuffles(reports) {
  if (!Array.isArray(reports) || reports.length === 0) {
    throw new Error("aggregateShuffles requires at least one score report");
  }
  const metricKeys = [
    "ga",
    "pa",
    "fga",
    "fta",
    "pga",
    "rga",
    "pta",
    "rta",
    "jobs_per_template",
    "templates_per_cluster",
  ];

  const summary = {};
  for (const key of metricKeys) {
    summary[key] = summarizeSeries(reports.map((r) => r[key]));
  }

  return {
    shuffles: reports.length,
    total_lines: reports[0].total_lines,
    ng: reports[0].ng,
    metrics: summary,
    runs: reports,
  };
}

/**
 * Format a single score report into a concise human-readable table.
 * @param {object} report
 * @param {{ title?: string, targets?: Record<string, number> | null }} [options]
 * @returns {string}
 */
export function formatScoreReport(
  report,
  { title = "Grouping Evaluation", targets = null } = {}
) {
  const fmt = (n) => n.toFixed(4);
  const lines = [
    title,
    "=".repeat(title.length),
    `Lines: ${report.total_lines} | Ground-truth templates (Ng): ${report.ng} | Predicted clusters (Np): ${report.np}`,
    `Exact group matches (Nc): ${report.nc} | Exact template matches (Nc_hat): ${report.nc_template}`,
    "",
    "Metric                Score    Target   Status",
    "--------------------  -------  -------  ------",
  ];

  const rows = [
    ["GA  (grouping acc.)", "ga", report.ga],
    ["PA  (parsing acc.)", "pa", report.pa],
    ["FGA (group F1)", "fga", report.fga],
    ["FTA (template F1)", "fta", report.fta],
  ];

  for (const [label, key, val] of rows) {
    const tgt = targets && typeof targets[key] === "number" ? targets[key] : null;
    const tgtStr = tgt !== null ? fmt(tgt) : "  -    ";
    const status = tgt !== null ? (val >= tgt ? "PASS" : "FAIL") : "-";
    lines.push(
      `${label.padEnd(20)}  ${fmt(val).padStart(7)}  ${tgtStr.padStart(7)}  ${status}`
    );
  }

  lines.push("");
  lines.push(
    `Detail: PGA=${fmt(report.pga)} RGA=${fmt(report.rga)} PTA=${fmt(report.pta)} RTA=${fmt(report.rta)}`
  );
  lines.push(
    `Cost:   jobs/template=${fmt(report.jobs_per_template)} (splits=${report.split_templates}) | templates/cluster=${fmt(report.templates_per_cluster)} (merges=${report.merged_clusters})`
  );

  return lines.join("\n");
}

/**
 * Format an aggregated multi-shuffle report (median + range per section 17).
 * @param {object} agg
 * @param {{ title?: string, targets?: Record<string, number> | null }} [options]
 * @returns {string}
 */
export function formatShuffleReport(
  agg,
  { title = "Grouping Evaluation (Shuffles)", targets = null } = {}
) {
  const fmt = (n) => n.toFixed(4);
  const lines = [
    title,
    "=".repeat(title.length),
    `Shuffles: ${agg.shuffles} | Lines: ${agg.total_lines} | Ground-truth templates (Ng): ${agg.ng}`,
    "",
    "Metric                Median   Range    Min      Max      Target   Status",
    "--------------------  -------  -------  -------  -------  -------  ------",
  ];

  const rows = [
    ["GA  (grouping acc.)", "ga"],
    ["PA  (parsing acc.)", "pa"],
    ["FGA (group F1)", "fga"],
    ["FTA (template F1)", "fta"],
    ["Jobs / template", "jobs_per_template"],
    ["Templates / cluster", "templates_per_cluster"],
  ];

  for (const [label, key] of rows) {
    const s = agg.metrics[key];
    const tgt = targets && typeof targets[key] === "number" ? targets[key] : null;
    const tgtStr = tgt !== null ? fmt(tgt) : "  -    ";
    const status = tgt !== null ? (s.median >= tgt ? "PASS" : "FAIL") : "-";
    lines.push(
      `${label.padEnd(20)}  ${fmt(s.median).padStart(7)}  ${fmt(s.range).padStart(7)}  ${fmt(s.min).padStart(7)}  ${fmt(s.max).padStart(7)}  ${tgtStr.padStart(7)}  ${status}`
    );
  }

  return lines.join("\n");
}
