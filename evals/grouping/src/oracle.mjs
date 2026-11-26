// Deterministic oracle adapters for the `sdk` and `otel` evidence tiers.
// Section 17: "On the `sdk` and `otel` conditions the template or the call site arrives
// with the record, so grouping must be 1.0, and a lower score is a bug."
//
// NOTE: These adapters handle ONLY `sdk` (via `record.tpl.strings`) and `otel`
// (via `code.file.path` + `code.line.number` lookup in the CallSite index).
// They do NOT replace the independent Drain miner (T2.3.1, services/loader) for
// `mined` or `text` conditions.

import { fnv1a64Hex } from "./prng.mjs";
import { buildProfileTemplate } from "./formatters.mjs";

/**
 * Group `sdk` condition records using only `record.tpl.strings` (section 6 route 2: SDK template hash).
 * @param {object[]} records
 * @returns {Array<{ line_id: number, cluster_id: string, template: string }>}
 */
export function runSdkOracle(records) {
  return records.map((rec, lineId) => {
    if (!rec.tpl || !Array.isArray(rec.tpl.strings)) {
      throw new Error(
        `SDK oracle requires record.tpl.strings on line_id=${lineId}`
      );
    }
    const template = rec.tpl.strings.join("<*>");
    const cluster_id = `sdk_${fnv1a64Hex(template)}`;
    return { line_id: lineId, cluster_id, template };
  });
}

/**
 * Group `otel` condition records using `attrs["code.file.path"]` + `attrs["code.line.number"]`
 * against the CallSite index (section 6 route 3: call-site key lookup).
 * Identical skeletons collapse to the same template group per section 4.
 *
 * @param {object[]} records
 * @param {object[]} callsites
 * @returns {Array<{ line_id: number, cluster_id: string, template: string }>}
 */
export function runOtelOracle(records, callsites) {
  const index = new Map();
  for (const cs of callsites) {
    if (cs.completeness === "opaque") continue;
    const key = `${cs.path}:${cs.line}`;
    if (!index.has(key)) {
      index.set(key, cs);
    }
  }

  return records.map((rec, lineId) => {
    const filePath = rec.attrs?.["code.file.path"];
    const lineNum = rec.attrs?.["code.line.number"];
    if (!filePath || !lineNum) {
      throw new Error(
        `OTel oracle requires attrs["code.file.path"] and attrs["code.line.number"] on line_id=${lineId}`
      );
    }
    const key = `${filePath}:${lineNum}`;
    const cs = index.get(key);
    if (!cs) {
      throw new Error(
        `OTel oracle could not resolve callsite ${key} on line_id=${lineId}`
      );
    }
    const template = buildProfileTemplate(cs, "bare");
    const cluster_id = `otel_${fnv1a64Hex(template)}`;
    return { line_id: lineId, cluster_id, template };
  });
}
