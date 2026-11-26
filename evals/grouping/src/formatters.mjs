// Formatter profiles from section 17:
//   - bare: the bare rendered message
//   - pino_json: a JSON object as pino writes it
//   - timestamp_level: a line with a timestamp and level prefix
import { formatIsoTime } from "./hole-generators.mjs";

/**
 * Map OTel severity number (0..24) to human-readable level name and pino numeric level.
 * @param {number | null} severity
 * @returns {{ name: string, pinoLevel: number, severity: number }}
 */
export function severityInfo(severity) {
  const s = Number.isInteger(severity) ? severity : 9;
  if (s >= 21) return { name: "FATAL", pinoLevel: 60, severity: s };
  if (s >= 17) return { name: "ERROR", pinoLevel: 50, severity: s };
  if (s >= 13) return { name: "WARN", pinoLevel: 40, severity: s };
  if (s >= 9) return { name: "INFO", pinoLevel: 30, severity: s };
  if (s >= 5) return { name: "DEBUG", pinoLevel: 20, severity: s };
  return { name: "TRACE", pinoLevel: 10, severity: s };
}

/**
 * Escape a string for inclusion inside a JSON double-quoted string literal (without outer quotes).
 * @param {string} s
 * @returns {string}
 */
function escapeJsonInner(s) {
  return JSON.stringify(s).slice(1, -1);
}

/**
 * Build the bare message string, canonical bare template string (with `<*>`),
 * and per-token static/dynamic breakdown from skeleton segments and generated hole values.
 *
 * @param {Array<{lit: string} | {hole: number}>} skeleton
 * @param {Map<number, { raw: string, value: unknown, class: string }>} holeValuesByNum
 * @returns {{ message: string, messageTemplate: string, tokens: Array<{text: string, is_variable: boolean, hole?: number, class?: string}> }}
 */
export function renderBareMessage(skeleton, holeValuesByNum) {
  let message = "";
  let messageTemplate = "";
  const tokens = [];

  for (const seg of skeleton) {
    if ("lit" in seg) {
      message += seg.lit;
      messageTemplate += seg.lit;
      const parts = seg.lit.trim().split(/\s+/).filter(Boolean);
      for (const part of parts) {
        tokens.push({ text: part, is_variable: false });
      }
    } else {
      const hv = holeValuesByNum.get(seg.hole);
      message += hv.raw;
      messageTemplate += "<*>";
      const parts = hv.raw.trim().split(/\s+/).filter(Boolean);
      if (parts.length === 0) {
        tokens.push({
          text: "",
          is_variable: true,
          hole: seg.hole,
          class: hv.class,
        });
      } else {
        for (const part of parts) {
          tokens.push({
            text: part,
            is_variable: true,
            hole: seg.hole,
            class: hv.class,
          });
        }
      }
    }
  }

  return { message, messageTemplate, tokens };
}

/**
 * Compute the canonical ground-truth template string for a callsite under a given formatter profile.
 * This is purely a function of the callsite and profile (independent of any line's dynamic values).
 *
 * @param {object} callsite
 * @param {"bare" | "pino_json" | "timestamp_level"} profile
 * @param {object} [hostMeta]
 * @returns {string}
 */
export function buildProfileTemplate(callsite, profile, hostMeta = {}) {
  const bareTemplate = callsite.skeleton
    .map((seg) => ("lit" in seg ? seg.lit : "<*>"))
    .join("");
  const sev = severityInfo(callsite.level);

  switch (profile) {
    case "bare":
      return bareTemplate;

    case "timestamp_level":
      return `<*> ${sev.name} ${bareTemplate}`;

    case "pino_json": {
      const pid = hostMeta.pid ?? 4201;
      const hostname = hostMeta.hostname ?? "bind-bench-01";
      const service = callsite.service ?? "default";
      const escapedMsgTemplate = callsite.skeleton
        .map((seg) => ("lit" in seg ? escapeJsonInner(seg.lit) : "<*>"))
        .join("");

      const parts = [
        `"level":${sev.pinoLevel}`,
        `"time":<*>`,
        `"pid":${pid}`,
        `"hostname":${JSON.stringify(hostname)}`,
        `"service":${JSON.stringify(service)}`,
        `"msg":"${escapedMsgTemplate}"`,
      ];

      for (const pk of callsite.payload_keys ?? []) {
        parts.push(`${JSON.stringify(pk.key)}:<*>`);
      }

      return `{${parts.join(",")}}`;
    }

    default:
      throw new Error(`Unsupported formatter profile: ${profile}`);
  }
}

/**
 * Format a rendered bare message into the requested formatter profile,
 * returning both the rendered body string and the exact ground-truth template for that body.
 *
 * @param {object} params
 * @param {"bare" | "pino_json" | "timestamp_level"} params.profile
 * @param {object} params.callsite
 * @param {string} params.message
 * @param {number} params.epochMs
 * @param {Record<string, unknown>} [params.payloadValues]
 * @param {object} [params.hostMeta]
 * @returns {{ body: string, groundTruthTemplate: string }}
 */
export function formatBody({
  profile,
  callsite,
  message,
  epochMs,
  payloadValues = {},
  hostMeta = {},
}) {
  const sev = severityInfo(callsite.level);
  const groundTruthTemplate = buildProfileTemplate(callsite, profile, hostMeta);

  switch (profile) {
    case "bare":
      return { body: message, groundTruthTemplate };

    case "timestamp_level":
      return {
        body: `${formatIsoTime(epochMs)} ${sev.name} ${message}`,
        groundTruthTemplate,
      };

    case "pino_json": {
      const pid = hostMeta.pid ?? 4201;
      const hostname = hostMeta.hostname ?? "bind-bench-01";
      const service = callsite.service ?? "default";
      const obj = {
        level: sev.pinoLevel,
        time: epochMs,
        pid,
        hostname,
        service,
        msg: message,
      };
      for (const pk of callsite.payload_keys ?? []) {
        if (Object.prototype.hasOwnProperty.call(payloadValues, pk.key)) {
          obj[pk.key] = payloadValues[pk.key];
        }
      }
      return {
        body: JSON.stringify(obj),
        groundTruthTemplate,
      };
    }

    default:
      throw new Error(`Unsupported formatter profile: ${profile}`);
  }
}
