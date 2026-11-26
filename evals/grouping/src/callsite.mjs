// CallSite JSON loader and validator following section 4 ("The call-site index holds every logging call per repo and commit").
import { readFileSync } from "node:fs";
import { fnv1a64Hex } from "./prng.mjs";
import { HOLE_CLASSES } from "./targets.mjs";

const VALID_LANGUAGES = new Set(["ts", "tsx", "js", "jsx", "swift"]);
const VALID_KINDS = new Set(["text", "object", "args"]);
const VALID_COMPLETENESS = new Set(["full", "partial", "opaque"]);
const VALID_RECOGNIZED_BY = new Set([
  "bound",
  "named",
  "wrapper",
  "declared",
  "configured",
]);
const VALID_HOLE_ORIGINS = new Set([
  "interpolation",
  "format_arg",
  "concat",
  "inlined",
  "opaque",
]);
const VALID_HOLE_CLASSES = new Set(HOLE_CLASSES);
const COMMIT_SHA_RE = /^[0-9a-f]{40}$/i;

/**
 * Compute skeleton_hash over the literal parts of a skeleton, matching section 4:
 * "Hash of the literal parts, computed with the function the loader applies to tpl.strings."
 * @param {Array<{lit: string} | {hole: number}>} skeleton
 * @returns {string} 16-char lowercase hex UInt64
 */
export function computeSkeletonHash(skeleton) {
  const strings = extractLiteralParts(skeleton);
  return fnv1a64Hex(JSON.stringify(strings));
}

/**
 * Convert skeleton segments into tagged-template literal parts (`tpl.strings`),
 * always of length `holeCount + 1` (alternating literal, hole, literal, ..., literal).
 * @param {Array<{lit: string} | {hole: number}>} skeleton
 * @returns {string[]}
 */
export function extractLiteralParts(skeleton) {
  const parts = [""];
  for (const seg of skeleton) {
    if ("lit" in seg) {
      parts[parts.length - 1] += seg.lit;
    } else if ("hole" in seg) {
      parts.push("");
    }
  }
  return parts;
}

/**
 * Validate and normalize a single CallSite object.
 * @param {object} raw
 * @param {object} defaults - optional repo_id / commit_sha inherited from wrapper manifest
 * @param {number} index
 */
export function validateCallSite(raw, defaults = {}, index = 0) {
  const ctx = `callsites[${index}]`;
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error(`${ctx}: expected an object`);
  }

  const repo_id = raw.repo_id ?? defaults.repo_id;
  if (typeof repo_id !== "string" || repo_id.length === 0) {
    throw new Error(`${ctx}: missing non-empty string repo_id`);
  }

  const commit_sha = raw.commit_sha ?? defaults.commit_sha;
  if (typeof commit_sha !== "string" || !COMMIT_SHA_RE.test(commit_sha)) {
    throw new Error(
      `${ctx}: commit_sha must be a 40-character hex string, got ${JSON.stringify(commit_sha)}`
    );
  }

  const path = raw.path;
  if (typeof path !== "string" || path.length === 0) {
    throw new Error(`${ctx}: missing non-empty string path`);
  }

  if (!Number.isInteger(raw.line) || raw.line < 1) {
    throw new Error(`${ctx}: line must be a 1-based integer`);
  }
  const end_line = raw.end_line ?? raw.line;
  if (!Number.isInteger(end_line) || end_line < raw.line) {
    throw new Error(`${ctx}: end_line must be an integer >= line`);
  }
  const column = raw.column ?? 1;
  if (!Number.isInteger(column) || column < 1) {
    throw new Error(`${ctx}: column must be a 1-based integer`);
  }

  if (typeof raw.symbol !== "string" || raw.symbol.length === 0) {
    throw new Error(`${ctx}: missing non-empty string symbol`);
  }

  if (!VALID_LANGUAGES.has(raw.language)) {
    throw new Error(`${ctx}: invalid language ${JSON.stringify(raw.language)}`);
  }

  if (typeof raw.logger !== "string" || raw.logger.length === 0) {
    throw new Error(`${ctx}: missing non-empty string logger`);
  }

  const recognized_by = raw.recognized_by ?? "bound";
  if (!VALID_RECOGNIZED_BY.has(recognized_by)) {
    throw new Error(
      `${ctx}: invalid recognized_by ${JSON.stringify(recognized_by)}`
    );
  }

  const level = raw.level ?? null;
  if (
    level !== null &&
    (!Number.isInteger(level) || level < 0 || level > 24)
  ) {
    throw new Error(`${ctx}: level must be null or integer 0..24`);
  }

  const kind = raw.kind ?? "text";
  if (!VALID_KINDS.has(kind)) {
    throw new Error(`${ctx}: invalid kind ${JSON.stringify(kind)}`);
  }

  if (!Array.isArray(raw.skeleton) || raw.skeleton.length === 0) {
    throw new Error(`${ctx}: skeleton must be a non-empty array`);
  }

  const skeletonHoleNums = new Set();
  const skeleton = raw.skeleton.map((seg, segIdx) => {
    if (!seg || typeof seg !== "object" || Array.isArray(seg)) {
      throw new Error(`${ctx}.skeleton[${segIdx}]: expected object`);
    }
    const hasLit = "lit" in seg;
    const hasHole = "hole" in seg;
    if (hasLit === hasHole) {
      throw new Error(
        `${ctx}.skeleton[${segIdx}]: must have exactly one of "lit" or "hole"`
      );
    }
    if (hasLit) {
      if (typeof seg.lit !== "string") {
        throw new Error(`${ctx}.skeleton[${segIdx}].lit: expected string`);
      }
      return { lit: seg.lit };
    }
    if (!Number.isInteger(seg.hole) || seg.hole < 0) {
      throw new Error(
        `${ctx}.skeleton[${segIdx}].hole: expected non-negative integer`
      );
    }
    if (skeletonHoleNums.has(seg.hole)) {
      throw new Error(
        `${ctx}.skeleton[${segIdx}].hole: duplicate hole index ${seg.hole}`
      );
    }
    skeletonHoleNums.add(seg.hole);
    return { hole: seg.hole };
  });

  const rawHoles = raw.holes ?? [];
  if (!Array.isArray(rawHoles)) {
    throw new Error(`${ctx}: holes must be an array`);
  }
  const holesByNum = new Map();
  const holes = rawHoles.map((hole, hIdx) => {
    if (!hole || typeof hole !== "object" || Array.isArray(hole)) {
      throw new Error(`${ctx}.holes[${hIdx}]: expected object`);
    }
    if (!Number.isInteger(hole.n) || hole.n < 0) {
      throw new Error(`${ctx}.holes[${hIdx}].n: expected non-negative integer`);
    }
    if (holesByNum.has(hole.n)) {
      throw new Error(`${ctx}.holes[${hIdx}].n: duplicate hole ${hole.n}`);
    }
    if (typeof hole.expr !== "string") {
      throw new Error(`${ctx}.holes[${hIdx}].expr: expected string`);
    }
    const class_hint = hole.class_hint ?? null;
    if (class_hint !== null && !VALID_HOLE_CLASSES.has(class_hint)) {
      throw new Error(
        `${ctx}.holes[${hIdx}].class_hint: invalid class ${JSON.stringify(class_hint)}`
      );
    }
    const origin = hole.origin ?? "interpolation";
    if (!VALID_HOLE_ORIGINS.has(origin)) {
      throw new Error(
        `${ctx}.holes[${hIdx}].origin: invalid origin ${JSON.stringify(origin)}`
      );
    }
    const normalized = {
      n: hole.n,
      expr: hole.expr,
      name_hint: hole.name_hint ?? null,
      type_hint: hole.type_hint ?? null,
      class_hint,
      origin,
      privacy: hole.privacy ?? null,
    };
    holesByNum.set(hole.n, normalized);
    return normalized;
  });

  for (const holeNum of skeletonHoleNums) {
    if (!holesByNum.has(holeNum)) {
      throw new Error(
        `${ctx}: skeleton references hole ${holeNum} missing from holes array`
      );
    }
  }

  const completeness = raw.completeness ?? "full";
  if (!VALID_COMPLETENESS.has(completeness)) {
    throw new Error(
      `${ctx}: invalid completeness ${JSON.stringify(completeness)}`
    );
  }

  const payload_keys = Array.isArray(raw.payload_keys)
    ? raw.payload_keys.map((pk, pkIdx) => {
        if (!pk || typeof pk !== "object" || typeof pk.key !== "string") {
          throw new Error(
            `${ctx}.payload_keys[${pkIdx}]: expected object with string key`
          );
        }
        return {
          key: pk.key,
          expr: typeof pk.expr === "string" ? pk.expr : pk.key,
          type_hint: pk.type_hint ?? null,
        };
      })
    : [];

  const skeleton_hash =
    raw.skeleton_hash !== undefined && raw.skeleton_hash !== null
      ? String(raw.skeleton_hash)
      : computeSkeletonHash(skeleton);

  const site_id =
    raw.site_id !== undefined && raw.site_id !== null
      ? String(raw.site_id)
      : fnv1a64Hex(
          `${repo_id}\0${path}\0${raw.symbol}\0${skeleton_hash}\0${raw.line}`
        );

  const sink_chain = Array.isArray(raw.sink_chain)
    ? raw.sink_chain.map(String)
    : [];
  const flags = Array.isArray(raw.flags) ? raw.flags.map(String) : [];

  return {
    site_id,
    repo_id,
    commit_sha: commit_sha.toLowerCase(),
    service: raw.service ?? defaults.service ?? null,
    path,
    line: raw.line,
    end_line,
    column,
    symbol: raw.symbol,
    language: raw.language,
    logger: raw.logger,
    sink_chain,
    recognized_by,
    level,
    kind,
    skeleton,
    holes,
    payload_keys,
    skeleton_hash,
    completeness,
    flags,
    extractor_version: Number.isInteger(raw.extractor_version)
      ? raw.extractor_version
      : 1,
  };
}

/**
 * Load and validate CallSite JSON from one or more file paths.
 * Supports:
 *   1) Repo manifest JSON: { repo_id, commit_sha, service?, callsites: [...] }
 *   2) JSON array of CallSite objects: [...]
 *   3) NDJSON: one CallSite JSON object per non-empty line
 * @param {string | string[]} filePaths
 * @returns {{ callsites: object[], repos: Array<{repo_id: string, commit_sha: string}> }}
 */
export function loadCallSites(filePaths) {
  const paths = Array.isArray(filePaths) ? filePaths : [filePaths];
  if (paths.length === 0) {
    throw new Error("At least one CallSite JSON file path is required");
  }

  const all = [];
  const repoMap = new Map();

  for (const filePath of paths) {
    const text = readFileSync(filePath, "utf8").trim();
    if (!text) {
      throw new Error(`CallSite file is empty: ${filePath}`);
    }

    let items;
    let defaults = {};

    if (text.startsWith("{") || text.startsWith("[")) {
      let parsed;
      try {
        parsed = JSON.parse(text);
      } catch {
        // Fallback to NDJSON when multiple JSON objects are present line-by-line.
        parsed = text
          .split(/\r?\n/)
          .filter((l) => l.trim().length > 0)
          .map((l, i) => {
            try {
              return JSON.parse(l);
            } catch (err) {
              throw new Error(
                `${filePath}:${i + 1}: invalid JSON (${err.message})`
              );
            }
          });
      }

      if (Array.isArray(parsed)) {
        items = parsed;
      } else if (parsed && Array.isArray(parsed.callsites)) {
        items = parsed.callsites;
        defaults = {
          repo_id: parsed.repo_id,
          commit_sha: parsed.commit_sha,
          service: parsed.service,
        };
      } else {
        throw new Error(
          `${filePath}: expected an array of CallSites or { callsites: [...] }`
        );
      }
    } else {
      throw new Error(`${filePath}: unsupported CallSite JSON format`);
    }

    for (let i = 0; i < items.length; i++) {
      const cs = validateCallSite(items[i], defaults, i);
      all.push(cs);
      const repoKey = `${cs.repo_id}@${cs.commit_sha}`;
      if (!repoMap.has(repoKey)) {
        repoMap.set(repoKey, {
          repo_id: cs.repo_id,
          commit_sha: cs.commit_sha,
        });
      }
    }
  }

  return {
    callsites: all,
    repos: Array.from(repoMap.values()),
  };
}
