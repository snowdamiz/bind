// Starting targets and reference anchors from docs/plan/17-testing-evaluation.md.

export const CONDITIONS = Object.freeze(["sdk", "otel", "text", "mined"]);

export const FORMATTER_PROFILES = Object.freeze([
  "bare",
  "pino_json",
  "timestamp_level",
]);

export const HOLE_CLASSES = Object.freeze([
  "word",
  "int",
  "float",
  "uuid",
  "hex",
  "ip",
  "time",
  "quoted",
  "json",
  "until",
  "rest",
]);

/**
 * Pipeline starting targets from section 17 ("Every metric has a definition, a starting target and an anchor").
 * On sdk and otel conditions, grouping must be 1.0 and any lower score is a bug.
 */
export const PIPELINE_TARGETS = Object.freeze({
  sdk: Object.freeze({ ga: 1.0, pa: 1.0, fga: 1.0, fta: 1.0 }),
  otel: Object.freeze({ ga: 1.0, pa: 1.0, fga: 1.0, fta: 1.0 }),
  text: Object.freeze({ ga: 0.98, pa: 0.95, fga: 0.95, fta: 0.9 }),
  mined: Object.freeze({ ga: 0.9, pa: 0.8, fga: 0.85, fta: 0.75 }),
});

/**
 * Standalone miner target for T2.3.1 (Drain alone, before any model exists) on the `mined` condition.
 */
export const MINER_ONLY_TARGETS = Object.freeze({
  mined: Object.freeze({ ga: 0.85, fga: 0.6 }),
});

/**
 * Informational Loghub-2.0 scale anchors quoted in section 17.
 * These come from a different corpus and are not direct comparison baselines.
 */
export const LOGHUB_2_ANCHORS = Object.freeze({
  drain: Object.freeze({ ga: 0.843, pa: 0.468, fga: 0.554, fta: 0.282 }),
  brain: Object.freeze({ ga: 0.843, pa: 0.416, fga: 0.718, fta: 0.354 }),
  lilac: Object.freeze({ ga: 0.927, pa: 0.842, fga: 0.924, fta: 0.81 }),
  scope: Object.freeze({ ga: 0.968, pa: 0.904, fga: 0.935, fta: 0.834 }),
});
