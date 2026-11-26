// Evidence-driven hole value generators covering all 11 section-5 hole classes,
// multi-token free text, and the 2% next-literal injection rule from section 17.
import { HOLE_CLASSES } from "./targets.mjs";

const VALID_CLASSES = new Set(HOLE_CLASSES);

const WORDS = [
  "checkout",
  "payment",
  "session",
  "inventory",
  "webhook",
  "worker",
  "shard",
  "replica",
  "cache",
  "gateway",
  "token",
  "refund",
  "invoice",
  "retry",
  "queue",
  "timeout",
  "upstream",
  "socket",
  "payload",
  "stream",
  "cursor",
  "manifest",
  "bucket",
  "segment",
  "lease",
  "frontier",
  "snapshot",
  "cluster",
  "policy",
  "channel",
];

const FREE_TEXT_PHRASES = [
  "connection reset by peer",
  "upstream gateway timed out",
  "card declined due to insufficient funds",
  "invalid webhook signature header",
  "database pool exhausted",
  "tls handshake failed",
  "rate limit exceeded",
  "context deadline exceeded waiting for shard",
  "unexpected eof",
  "retry budget depleted for checkout flow",
  "cache miss",
  "background sync completed after network recovery",
  "duplicate idempotency key detected",
  "stale session token",
  "partial batch rejected by downstream service",
  "permission denied",
];

const HTTP_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE"];
const HTTP_STATUSES = [200, 201, 204, 400, 401, 403, 404, 409, 429, 500, 502, 503];
const CURRENCIES = ["USD", "EUR", "GBP", "CAD", "JPY"];
const REGIONS = ["us-east-1", "us-west-2", "eu-west-1", "ap-southeast-1"];
const STATUS_WORDS = ["active", "pending", "completed", "failed", "canceled", "retrying"];
const URL_PATHS = [
  "/api/v1/orders",
  "/api/v1/checkout",
  "/api/v1/payments/capture",
  "/api/v1/users/profile",
  "/api/v1/sessions",
  "/healthz",
];
const SYSLOG_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/**
 * Infer a section-5 hole class from CallSite hole evidence:
 *   1) explicit class_hint
 *   2) type_hint
 *   3) origin ("opaque" -> until / rest)
 *   4) name_hint and expr heuristics
 *   5) fallback to "word"
 *
 * @param {object} hole
 * @param {boolean} hasNextLiteral - whether a literal segment follows this hole in the skeleton
 * @returns {string} one of HOLE_CLASSES
 */
export function inferHoleClass(hole, hasNextLiteral) {
  if (hole.class_hint && VALID_CLASSES.has(hole.class_hint)) {
    return hole.class_hint;
  }

  const typeHint = (hole.type_hint ?? "").toLowerCase().trim();
  const ident = `${hole.name_hint ?? ""} ${hole.expr ?? ""}`.toLowerCase();

  // Check explicit type annotations first when unambiguous.
  if (typeHint) {
    if (/^(int|int8|int16|int32|int64|uint|uint32|uint64|integer|long)$/.test(typeHint)) {
      return "int";
    }
    if (/^(float|float32|float64|double|decimal|number)$/.test(typeHint)) {
      // Narrow `number` using expression/name hints if it looks integer-valued.
      if (
        typeHint === "number" &&
        /\b(count|ms|millis|cents|port|status|code|bytes|size|retries|attempt|line|qty|quantity|total|len|length|age|id|idx|index)\b/.test(
          ident
        )
      ) {
        return "int";
      }
      return "float";
    }
    if (/^(timestamp|date|datetime|instant|iso8601)$/.test(typeHint)) {
      return "time";
    }
    if (/^(json|object|record|map|dict|anyobject)$/.test(typeHint)) {
      return "json";
    }
    if (/^(uuid|guid)$/.test(typeHint)) {
      return "uuid";
    }
    if (/^(bool|boolean|enum)$/.test(typeHint)) {
      return "word";
    }
  }

  // Opaque holes (e.g. err.message, JSON.stringify, dynamic helper) produce multi-token text.
  if (hole.origin === "opaque") {
    return hasNextLiteral ? "until" : "rest";
  }

  // Expression and name hints.
  if (/(uuid|guid|trace_?id|request_?id|correlation_?id)/.test(ident)) {
    return "uuid";
  }
  if (/(remote_?addr|client_?ip|ip_?addr|\bip\b)/.test(ident)) {
    return "ip";
  }
  if (/(commit|sha|digest|checksum|hash|\bhex\b)/.test(ident)) {
    return "hex";
  }
  if (/(timestamp|created_?at|updated_?at|started_?at|expires_?at|\bdate\b|\btime\b)/.test(ident)) {
    return "time";
  }
  if (/(json|payload|metadata|meta|body_?obj|config|stringify)/.test(ident)) {
    return "json";
  }
  if (/(quoted|label|display_?name|subject)/.test(ident)) {
    return "quoted";
  }
  if (
    /(error\.?message|err\.?message|localizeddescription|\berror\b|\breason\b|\bmessage\b|\bdetail\b|\bdescription\b|\bsummary\b|user_?agent|\bquery\b)/.test(
      ident
    )
  ) {
    return hasNextLiteral ? "until" : "rest";
  }
  if (/(price|amount_?usd|rate|ratio|latency_?sec|score|percent|pct|\busd\b)/.test(ident)) {
    return "float";
  }
  if (
    /(cents|duration|elapsed|\bms\b|count|bytes|size|port|status_?code|\bstatus\b|retries|attempt|qty|quantity|limit|offset|delta|\bline\b)/.test(
      ident
    )
  ) {
    return "int";
  }

  return "word";
}

/**
 * Determine whether a hole class can legally carry an injected next-literal snippet.
 * Structured classes like int/float/uuid/hex/ip/time stay valid for their class.
 * @param {string} holeClass
 * @param {string | null} nextLit
 * @returns {boolean}
 */
export function isNextLiteralEligible(holeClass, nextLit) {
  if (!nextLit || nextLit.trim().length === 0) {
    return false;
  }
  return (
    holeClass === "word" ||
    holeClass === "quoted" ||
    holeClass === "json" ||
    holeClass === "until" ||
    holeClass === "rest"
  );
}

/**
 * Format a deterministic ISO 8601 UTC timestamp from epoch milliseconds.
 * @param {number} epochMs
 * @returns {string}
 */
export function formatIsoTime(epochMs) {
  return new Date(epochMs).toISOString();
}

/**
 * Generate a single deterministic value for a hole, returning both raw rendered text
 * and the typed value for the manifest and SDK `tpl.args`.
 *
 * @param {object} params
 * @param {string} params.holeClass
 * @param {object} params.hole
 * @param {string | null} params.nextLit
 * @param {number} params.nextLiteralRate
 * @param {number} params.baseEpochMs
 * @param {ReturnType<import("./prng.mjs").createPrng>} params.prng
 * @returns {{ raw: string, value: unknown, class: string, injected_next_literal: boolean }}
 */
export function generateHoleValue({
  holeClass,
  hole,
  nextLit,
  nextLiteralRate,
  baseEpochMs,
  prng,
}) {
  const ident = `${hole.name_hint ?? ""} ${hole.expr ?? ""}`.toLowerCase();
  const typeHint = (hole.type_hint ?? "").toLowerCase();

  // Check 2% next-literal injection for eligible holes followed by a literal segment.
  if (
    isNextLiteralEligible(holeClass, nextLit) &&
    prng.chance(nextLiteralRate)
  ) {
    const raw = generateNextLiteralValue(holeClass, nextLit, prng);
    let value = raw;
    if (holeClass === "json") {
      value = JSON.parse(raw);
    } else if (holeClass === "quoted") {
      value = raw.slice(1, -1);
    }
    return {
      raw,
      value,
      class: holeClass,
      injected_next_literal: true,
    };
  }

  switch (holeClass) {
    case "word": {
      if (typeHint === "bool" || typeHint === "boolean") {
        const b = prng.chance(0.5);
        return { raw: String(b), value: b, class: "word", injected_next_literal: false };
      }
      const raw = generateWord(ident, prng);
      return { raw, value: raw, class: "word", injected_next_literal: false };
    }

    case "int": {
      const n = generateInt(ident, prng);
      return { raw: String(n), value: n, class: "int", injected_next_literal: false };
    }

    case "float": {
      const f = generateFloat(ident, prng);
      const raw = f.toFixed(prng.pick([1, 2, 3]));
      return { raw, value: Number(raw), class: "float", injected_next_literal: false };
    }

    case "uuid": {
      const raw = [
        prng.hex(8),
        prng.hex(4),
        `4${prng.hex(3)}`,
        `${prng.pick(["8", "9", "a", "b"])}${prng.hex(3)}`,
        prng.hex(12),
      ].join("-");
      return { raw, value: raw, class: "uuid", injected_next_literal: false };
    }

    case "hex": {
      const len = /(commit|sha)/.test(ident) ? 40 : prng.pick([8, 12, 16]);
      const raw = prng.hex(len);
      return { raw, value: raw, class: "hex", injected_next_literal: false };
    }

    case "ip": {
      let raw;
      if (prng.chance(0.85)) {
        raw = `${prng.pick([10, 172, 192])}.${prng.int(0, 255)}.${prng.int(0, 255)}.${prng.int(1, 254)}`;
      } else {
        raw = `2001:db8:${prng.hex(4)}::${prng.hex(4)}`;
      }
      return { raw, value: raw, class: "ip", injected_next_literal: false };
    }

    case "time": {
      const offsetMs = prng.int(-3600_000, 3600_000);
      const d = new Date(baseEpochMs + offsetMs);
      let raw;
      const roll = prng.next();
      if (roll < 0.8) {
        raw = d.toISOString();
      } else if (roll < 0.9) {
        // Syslog format (multi-token): "Nov 26 14:38:27"
        const mon = SYSLOG_MONTHS[d.getUTCMonth()];
        const day = String(d.getUTCDate()).padStart(2, " ");
        const hh = String(d.getUTCHours()).padStart(2, "0");
        const mm = String(d.getUTCMinutes()).padStart(2, "0");
        const ss = String(d.getUTCSeconds()).padStart(2, "0");
        raw = `${mon} ${day} ${hh}:${mm}:${ss}`;
      } else {
        // Apache common log format: "26/Nov/2026:14:38:27 +0000"
        const mon = SYSLOG_MONTHS[d.getUTCMonth()];
        const day = String(d.getUTCDate()).padStart(2, "0");
        const hh = String(d.getUTCHours()).padStart(2, "0");
        const mm = String(d.getUTCMinutes()).padStart(2, "0");
        const ss = String(d.getUTCSeconds()).padStart(2, "0");
        raw = `${day}/${mon}/${d.getUTCFullYear()}:${hh}:${mm}:${ss} +0000`;
      }
      return {
        raw,
        value: d.getTime(),
        class: "time",
        injected_next_literal: false,
      };
    }

    case "quoted": {
      const phrase = generateFreeText(prng, 1, 4, nextLit);
      const useSingle = prng.chance(0.3);
      if (useSingle) {
        const escaped = phrase.replace(/\\/g, "\\\\").replace(/'/g, "\\'");
        return {
          raw: `'${escaped}'`,
          value: phrase,
          class: "quoted",
          injected_next_literal: false,
        };
      }
      // Include occasional escaped inner quote to exercise quote lexing.
      const withEsc = prng.chance(0.2)
        ? `${phrase} \\"${prng.pick(WORDS)}\\"`
        : phrase.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
      return {
        raw: `"${withEsc}"`,
        value: phrase,
        class: "quoted",
        injected_next_literal: false,
      };
    }

    case "json": {
      let obj;
      if (prng.chance(0.75)) {
        obj = {
          id: `${prng.pick(["sku", "item", "job"])}_${prng.hex(4)}`,
          qty: prng.int(1, 20),
          ok: prng.chance(0.8),
        };
      } else {
        const count = prng.int(1, 3);
        obj = Array.from({ length: count }, () => prng.pick(WORDS));
      }
      const raw = JSON.stringify(obj);
      return { raw, value: obj, class: "json", injected_next_literal: false };
    }

    case "until": {
      const raw = generateFreeText(prng, 1, 5, nextLit);
      return { raw, value: raw, class: "until", injected_next_literal: false };
    }

    case "rest": {
      const raw = generateFreeText(prng, 2, 6, null);
      return { raw, value: raw, class: "rest", injected_next_literal: false };
    }

    default:
      throw new Error(`Unsupported hole class: ${holeClass}`);
  }
}

function generateWord(ident, prng) {
  if (/order/.test(ident)) return `ord_${prng.hex(6)}`;
  if (/user|actor|customer/.test(ident)) return `usr_${prng.int(1000, 99999)}`;
  if (/account|org|tenant/.test(ident)) return `acct_${prng.hex(5)}`;
  if (/email/.test(ident)) return `user${prng.int(1, 9999)}@example.com`;
  if (/method/.test(ident)) return prng.pick(HTTP_METHODS);
  if (/path|route|url|endpoint/.test(ident)) return prng.pick(URL_PATHS);
  if (/currency/.test(ident)) return prng.pick(CURRENCIES);
  if (/region|zone/.test(ident)) return prng.pick(REGIONS);
  if (/status|state/.test(ident)) return prng.pick(STATUS_WORDS);
  if (/sku|product|item/.test(ident)) return `sku_${prng.int(100, 9999)}`;
  if (/session/.test(ident)) return `sess_${prng.hex(8)}`;
  return `${prng.pick(WORDS)}_${prng.hex(4)}`;
}

function generateInt(ident, prng) {
  if (/status|code/.test(ident)) return prng.pick(HTTP_STATUSES);
  if (/port/.test(ident)) return prng.int(3000, 9999);
  if (/cents|amount/.test(ident)) return prng.int(99, 99999);
  if (/ms|duration|elapsed|latency/.test(ident)) return prng.int(1, 4500);
  if (/bytes|size/.test(ident)) return prng.int(64, 65536);
  if (/retries|attempt/.test(ident)) return prng.int(1, 5);
  if (/delta|offset|diff/.test(ident)) return prng.int(-50, 50);
  return prng.int(0, 10000);
}

function generateFloat(ident, prng) {
  if (/rate|ratio|score|pct|percent/.test(ident)) {
    return prng.int(0, 1000) / 1000;
  }
  if (/delta|offset|diff/.test(ident)) {
    return prng.int(-5000, 5000) / 100;
  }
  return prng.int(1, 50000) / 100;
}

function generateFreeText(prng, minWords, maxWords, avoidLiteral) {
  // Mix realistic variable-length phrases and generated word runs so token count varies.
  let candidate;
  if (prng.chance(0.55)) {
    candidate = prng.pick(FREE_TEXT_PHRASES);
  } else {
    const count = prng.int(minWords, maxWords);
    const tokens = [];
    for (let i = 0; i < count; i++) {
      tokens.push(prng.pick(WORDS));
    }
    candidate = tokens.join(" ");
  }

  // Ensure normal (non-injected) values do not accidentally contain the next literal.
  if (avoidLiteral && avoidLiteral.trim().length > 0 && candidate.includes(avoidLiteral)) {
    const safeWords = WORDS.filter((w) => !avoidLiteral.includes(w));
    const count = prng.int(minWords, maxWords);
    candidate = Array.from({ length: count }, () => prng.pick(safeWords)).join(" ");
  }
  return candidate;
}

function generateNextLiteralValue(holeClass, nextLit, prng) {
  const trimmed = nextLit.trim();
  const prefix = prng.pick(WORDS);
  const suffix = prng.pick(WORDS);

  switch (holeClass) {
    case "word": {
      // Keep valid `word` (no whitespace): embed exact nextLit if space-free, else trimmed token.
      const piece = /\s/.test(nextLit) ? trimmed.replace(/\s+/g, "_") : nextLit;
      return `${prefix}_${piece}_${suffix}`;
    }
    case "quoted": {
      const inner = `${prefix}${nextLit}${suffix}`
        .replace(/\\/g, "\\\\")
        .replace(/"/g, '\\"');
      return `"${inner}"`;
    }
    case "json": {
      return JSON.stringify({ note: `${prefix}${nextLit}${suffix}`, code: prng.int(1, 99) });
    }
    case "until":
    case "rest": {
      return `${prefix}${nextLit}${suffix}`;
    }
    default:
      return `${prefix}${nextLit}${suffix}`;
  }
}

/**
 * Derive a deterministic field name for a hole from its CallSite metadata.
 * @param {object} hole
 * @param {Set<string>} usedNames
 * @returns {string}
 */
export function deriveFieldName(hole, usedNames) {
  const baseSource =
    (hole.name_hint && hole.name_hint.trim()) ||
    (hole.expr && hole.expr.trim()) ||
    `hole_${hole.n}`;

  let name = baseSource
    .replace(/[^a-zA-Z0-9]+/g, "_")
    .replace(/^_+|_+$/g, "")
    .toLowerCase();

  if (!name || /^\d/.test(name)) {
    name = `hole_${hole.n}`;
  }

  if (usedNames.has(name)) {
    name = `${name}_${hole.n}`;
  }
  usedNames.add(name);
  return name;
}
