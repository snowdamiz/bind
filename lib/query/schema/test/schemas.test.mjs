import { describe, it } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import {
  SCHEMA_ROOT,
  createValidator,
  loadDocument,
} from "../scripts/validate.mjs";

const VALID_DIR = path.join(SCHEMA_ROOT, "fixtures", "valid");
const INVALID_DIR = path.join(SCHEMA_ROOT, "fixtures", "invalid");
const VALIDATE_SCRIPT = path.join(SCHEMA_ROOT, "scripts", "validate.mjs");
const PLAN_DIR = path.resolve(SCHEMA_ROOT, "../../../docs/plan");

const validator = createValidator();

function clone(value) {
  return structuredClone(value);
}

const VALID_QUERIES = [
  "query-section7-series.json",
  "query-section12-alert-scalar.json",
  "query-01-scalar.json",
  "query-01b-scalar-project.json",
  "query-02-series.json",
  "query-03-breakdown.json",
  "query-03b-breakdown-two-fields.json",
  "query-04-funnel.json",
  "query-05-retention.json",
  "query-06-distribution.json",
  "query-07-rows.json",
  "query-08-logs-ir.json",
  "query-08b-logs-wire.json",
  "query-09-entities.json",
  "query-10-entity-timeline.json",
];

const VALID_BUILTINS = ["builtin-section12-error-rate.json"];

const VALID_ITEMS = [
  "item-section7-timeseries.json",
  "item-metric-tile-scalar.json",
  "item-metric-tile-series.json",
  "item-bar.json",
  "item-funnel.json",
  "item-retention.json",
  "item-distribution.json",
  "item-heatmap.json",
  "item-table-breakdown.json",
  "item-table-rows.json",
  "item-log-stream.json",
  "item-entity-list.json",
  "item-entity-timeline.json",
  "item-alert-list.json",
  "item-note.json",
];

const INVALID_QUERIES = [
  "01-query-unknown-kind.json",
  "02-query-unknown-aggregation.json",
  "03-query-sum-missing-field.json",
  "04-query-count-with-field.json",
  "05-query-measure-agg-and-formula.json",
  "06-query-malformed-formula-function-call.json",
  "07-query-formula-with-where.json",
  "08-query-source-mixed-event-and-scope.json",
  "09-query-source-project-id-authority.json",
  "10-query-top-level-tenant-authority.json",
  "11-query-filter-project-id-authority.json",
  "12-query-bad-event-id-prefix.json",
  "13-query-bad-field-id-raw-slot.json",
  "14-query-project-scope-field-id-in-groupby.json",
  "15-query-project-scope-field-id-in-where.json",
  "16-query-project-scope-numeric-agg.json",
  "17-query-unknown-groupby-dimension.json",
  "18-query-breakdown-empty-groupby.json",
  "19-query-breakdown-three-dimensions.json",
  "20-query-malformed-where-severity-contains.json",
  "21-query-malformed-where-empty-in.json",
  "22-query-logs-numeric-from-ns.json",
  "23-query-logs-mixed-time-and-from-ns.json",
  "24-query-logs-postgres-timestamp.json",
  "25-query-logs-cursor-u64-overflow.json",
  "26-query-logs-cursor-with-relative-range.json",
];

const INVALID_ITEMS = [
  "27-item-primitive-pie-rejected.json",
  "28-item-mismatched-primitive-kind.json",
  "29-item-bar-two-dimensions.json",
  "30-item-heatmap-single-dimension.json",
  "31-item-alert-list-with-query.json",
  "32-item-note-non-scalar-binding.json",
  "33-item-unknown-config-key.json",
  "34-item-bad-id-prefix.json",
  "35-item-layout-out-of-grid.json",
  "36-item-log-stream-with-cursor.json",
];

function jsonExample(markdown, heading) {
  const marker = `${heading}\n`;
  assert.equal(markdown.split(marker).length, 2, `Expected one ${heading}`);
  const section = markdown.split(marker)[1];
  const block = section.match(/^\s*```json\n([\s\S]*?)\n```/);
  assert.ok(block, `Expected a JSON example immediately after ${heading}`);
  return JSON.parse(block[1]);
}

describe("T5.1.1 named check against the actual plan", () => {
  const plan = fs.readFileSync(path.join(PLAN_DIR, "07-dashboard-primitives.md"), "utf8");
  const series = jsonExample(plan, "### Example");
  const item = jsonExample(plan, "## Item spec");

  it("validates the actual section 7 series example without edits", () => {
    assert.deepEqual(series, loadDocument(path.join(VALID_DIR, "query-section7-series.json")));
    const result = validator.validateQueryIr(series);
    assert.equal(result.valid, true, result.formattedErrors.join("\n"));
  });

  it("validates the actual section 7 ItemSpec, expanding only the documented query placeholder", () => {
    assert.deepEqual(item.query, { kind: "series", "...": "as in the example above" });
    const expanded = { ...item, query: series };
    assert.deepEqual(expanded, loadDocument(path.join(VALID_DIR, "item-section7-timeseries.json")));
    const result = validator.validateItemSpec(expanded);
    assert.equal(result.valid, true, result.formattedErrors.join("\n"));
    assert.equal(Object.hasOwn(expanded, "spec_version"), false);
    assert.equal(validator.validatePersistedItemSpec(expanded).valid, false);
    assert.equal(validator.validatePersistedItemSpec({ ...expanded, spec_version: 1 }).valid, true);
  });

  it("validates section 12's actual alert IR example without inserting time", () => {
    const alerts = fs.readFileSync(path.join(PLAN_DIR, "12-alerts.md"), "utf8");
    const block = alerts.match(/```json\n([\s\S]*?)\n```/);
    assert.ok(block);
    const { query } = JSON.parse(block[1]);
    assert.deepEqual(query, loadDocument(path.join(VALID_DIR, "query-section12-alert-scalar.json")));
    const result = validator.validateQueryIr(query);
    assert.equal(result.valid, true, result.formattedErrors.join("\n"));
    assert.equal(Object.hasOwn(query, "time"), false);
    const builtin = alerts.match(/written as `(\{ "builtin": [^\n]+?\})`/);
    assert.ok(builtin);
    const shorthand = JSON.parse(builtin[1]);
    assert.deepEqual(shorthand, loadDocument(path.join(VALID_DIR, "builtin-section12-error-rate.json")));
    assert.equal(validator.validateBuiltinRollup(shorthand).valid, true);
  });
});

describe("Schema compilation and closed catalogs (§7)", () => {
  it("compiles query-common, query-ir, and item-spec schemas under Draft 2020-12 strict mode", () => {
    assert.equal(
      validator.schemas.common.$schema,
      "https://json-schema.org/draft/2020-12/schema"
    );
    assert.equal(
      validator.schemas.queryIr.$schema,
      "https://json-schema.org/draft/2020-12/schema"
    );
    assert.equal(
      validator.schemas.itemSpec.$schema,
      "https://json-schema.org/draft/2020-12/schema"
    );
  });

  it("matches the exact closed catalogs declared in §7", () => {
    const commonDefs = validator.schemas.common.$defs;
    const itemDefs = validator.schemas.itemSpec.$defs;

    assert.deepEqual(commonDefs.QueryKind.enum, [
      "scalar",
      "series",
      "breakdown",
      "funnel",
      "retention",
      "distribution",
      "rows",
      "logs",
      "entities",
      "entity_timeline",
    ]);
    assert.deepEqual(commonDefs.Aggregation.enum, [
      "count",
      "count_distinct",
      "sum",
      "avg",
      "min",
      "max",
      "p50",
      "p90",
      "p95",
      "p99",
      "rate",
    ]);
    assert.deepEqual(commonDefs.FilterOp.enum, [
      "eq",
      "ne",
      "in",
      "gt",
      "gte",
      "lt",
      "lte",
      "contains",
      "exists",
    ]);
    assert.deepEqual(commonDefs.BuiltinGroupByDimension.enum, [
      "event",
      "template",
      "env",
      "service",
      "release",
      "severity",
    ]);
    assert.deepEqual(commonDefs.BuiltinFilterField.enum, [
      "env",
      "service",
      "release",
      "severity",
    ]);
    assert.deepEqual(commonDefs.BuiltinRollupShorthand.enum, [
      "log_count",
      "error_count",
      "error_rate",
      "event_count",
      "active_actors",
    ]);
    assert.deepEqual(commonDefs.AnnotationSource.enum, [
      "deploys",
      "alerts",
      "parser_changes",
    ]);
    assert.deepEqual(itemDefs.DisplayPrimitive.enum, [
      "metric_tile",
      "timeseries",
      "bar",
      "funnel",
      "retention",
      "distribution",
      "heatmap",
      "table",
      "log_stream",
      "entity_list",
      "entity_timeline",
      "alert_list",
      "note",
    ]);
    assert.deepEqual(itemDefs.OwnershipOrigin.enum, [
      "agent",
      "user",
      "system",
    ]);
  });

  it("exercises every valid and invalid fixture file on disk", () => {
    const validOnDisk = fs.readdirSync(VALID_DIR).sort();
    const invalidOnDisk = fs.readdirSync(INVALID_DIR).sort();
    assert.deepEqual(
      [...VALID_QUERIES, ...VALID_BUILTINS, ...VALID_ITEMS].sort(),
      validOnDisk
    );
    assert.deepEqual([...INVALID_QUERIES, ...INVALID_ITEMS].sort(), invalidOnDisk);
  });
});

describe("Valid Query IR fixtures (§7 plan example + all 10 query kinds)", () => {
  it("covers all ten query kinds in representative fixtures", () => {
    const covered = new Set(
      VALID_QUERIES.map((file) => loadDocument(path.join(VALID_DIR, file)).kind)
    );
    assert.deepEqual(
      [...covered].sort(),
      [...validator.schemas.common.$defs.QueryKind.enum].sort()
    );
  });

  for (const filename of VALID_QUERIES) {
    it(`accepts valid Query IR fixture: ${filename}`, () => {
      const doc = loadDocument(path.join(VALID_DIR, filename));
      const result = validator.validateQueryIr(doc);
      assert.equal(
        result.valid,
        true,
        `Expected ${filename} to be valid, got errors:\n${result.formattedErrors.join("\n")}`
      );
    });
  }

  for (const filename of VALID_BUILTINS) {
    it(`accepts valid named rollup shorthand fixture: ${filename}`, () => {
      const doc = loadDocument(path.join(VALID_DIR, filename));
      const result = validator.validateBuiltinRollup(doc);
      assert.equal(
        result.valid,
        true,
        `Expected ${filename} to be valid, got errors:\n${result.formattedErrors.join("\n")}`
      );
    });
  }
});

describe("Valid ItemSpec fixtures (§7 plan example + all 13 display primitives)", () => {
  it("covers all thirteen display primitives in representative fixtures", () => {
    const covered = new Set(
      VALID_ITEMS.map((file) => loadDocument(path.join(VALID_DIR, file)).primitive)
    );
    assert.deepEqual(
      [...covered].sort(),
      [...validator.schemas.itemSpec.$defs.DisplayPrimitive.enum].sort()
    );
  });

  for (const filename of VALID_ITEMS) {
    it(`accepts valid ItemSpec fixture: ${filename}`, () => {
      const doc = loadDocument(path.join(VALID_DIR, filename));
      const result = validator.validateItemSpec(doc);
      assert.equal(
        result.valid,
        true,
        `Expected ${filename} to be valid, got errors:\n${result.formattedErrors.join("\n")}`
      );
      if (filename !== "item-section7-timeseries.json") {
        assert.equal(validator.validatePersistedItemSpec(doc).valid, true);
      }
    });
  }
});

describe("Invalid Query IR fixtures", () => {
  for (const filename of INVALID_QUERIES) {
    it(`rejects invalid Query IR fixture: ${filename}`, () => {
      const doc = loadDocument(path.join(INVALID_DIR, filename));
      const result = validator.validateQueryIr(doc);
      assert.equal(result.valid, false, `Expected ${filename} to fail validation`);
      assert.ok(result.formattedErrors.length > 0);
    });
  }
});

describe("Invalid ItemSpec fixtures", () => {
  for (const filename of INVALID_ITEMS) {
    it(`rejects invalid ItemSpec fixture: ${filename}`, () => {
      const doc = loadDocument(path.join(INVALID_DIR, filename));
      const result = validator.validateItemSpec(doc);
      assert.equal(result.valid, false, `Expected ${filename} to fail validation`);
      assert.ok(result.formattedErrors.length > 0);
    });
  }
});

describe("Tenant authority and logs read wire boundary invariants", () => {
  const baseLogsWire = loadDocument(path.join(VALID_DIR, "query-08b-logs-wire.json"));
  const baseSeries = loadDocument(path.join(VALID_DIR, "query-section7-series.json"));
  const baseItem = loadDocument(path.join(VALID_DIR, "item-section7-timeseries.json"));

  it("rejects caller-supplied tenant or project authority across Query IR and ItemSpec", () => {
    const authorityKeys = [
      "project_id",
      "tenant_id",
      "org_id",
      "organization_id",
      "SQL_bind_project",
    ];
    for (const key of authorityKeys) {
      assert.equal(
        validator.validateQueryIr({ ...clone(baseSeries), [key]: "4294967292" }).valid,
        false,
        `Query IR root must reject ${key}`
      );
      assert.equal(
        validator.validateQueryIr({ ...clone(baseLogsWire), [key]: "4294967292" }).valid,
        false,
        `Logs wire query must reject ${key}`
      );
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          source: { event: "evt_01JD8Q2KZZ", [key]: "4294967292" },
        }).valid,
        false,
        `Source must reject ${key}`
      );
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          filters: [{ field: key, op: "eq", value: "4294967292" }],
        }).valid,
        false,
        `Filters must reject ${key}`
      );
      assert.equal(
        validator.validateItemSpec({ ...clone(baseItem), [key]: "4294967292" }).valid,
        false,
        `ItemSpec root must reject ${key}`
      );
    }

    // Top-level scope is not part of the resolved logs read shape.
    assert.equal(
      validator.validateQueryIr({ ...clone(baseLogsWire), scope: "project" }).valid,
      false
    );
  });

  it("enforces exact Int64/UInt64 decimal strings and logs wire limits", () => {
    // Valid Int64 boundaries.
    assert.equal(
      validator.validateQueryIr({
        kind: "logs",
        from_ns: "-9223372036854775808",
        until_ns: "9223372036854775807",
        page_after: null,
      }).valid,
      true
    );

    // Invalid Int64/UInt64 wire forms
    for (const badPatch of [
      { from_ns: "9223372036854775808" },
      { from_ns: "-9223372036854775809" },
      { from_ns: "01" },
      { from_ns: "+100" },
      { from_ns: "-0" },
      { limit: 0 },
      { limit: 201 },
      { limit: 1.5 },
      { filters: [{ field: "severity", op: "eq", value: 256 }] },
      { filters: [{ field: "severity", op: "eq", value: -1 }] },
      { filters: [{ field: "severity", op: "exists", value: false }] },
      { filters: [{ field: "template_id", op: "eq", value: 1 }] },
      { filters: [{ field: "template_id", op: "contains", value: "12" }] },
      { filters: [{ field: "service", op: "in", value: Array(17).fill("api") }] },
      { filters: Array(17).fill({ field: "env", op: "eq", value: "prod" }) },
      { text: "a".repeat(257) },
      { text: "" },
    ]) {
      const candidate = { ...clone(baseLogsWire), ...badPatch };
      assert.equal(
        validator.validateQueryIr(candidate).valid,
        false,
        `Expected logs wire rejection for ${JSON.stringify(badPatch)}`
      );
    }
  });

  it("accepts strict RFC 3339 instants and rejects non-RFC3339 or impossible dates", () => {
    for (const [from, until] of [
      ["2026-11-25T00:00:00Z", "2026-11-26T00:00:00Z"],
      ["2026-11-25T00:00:00.123456789Z", "2026-11-26T00:00:00.000000001-05:00"],
      ["2024-02-29T00:00:00Z", "2024-03-01T00:00:00Z"],
    ]) {
      assert.equal(
        validator.validateQueryIr({ kind: "logs", time: { from, until } }).valid,
        true,
        `Expected valid RFC 3339 range ${from}..${until}`
      );
    }

    for (const badTime of [
      { from: "2026-11-25 00:00:00+00", until: "2026-11-26 00:00:00+00" },
      { from: "2026-02-30T00:00:00Z", until: "2026-03-01T00:00:00Z" },
      { from: "2026-11-25T00:00:00Z" },
      { from: "2026-11-25T00:00:00Z", until_ns: "1795701600000000000" },
      { range: "0d" },
      { range: "-7d" },
      { range: "7d", from: "2026-11-25T00:00:00Z", until: "2026-11-26T00:00:00Z" },
      {},
    ]) {
      assert.equal(
        validator.validateQueryIr({ kind: "logs", time: badTime }).valid,
        false,
        `Expected invalid time spec ${JSON.stringify(badTime)}`
      );
    }
  });
});

describe("Aggregations, formulas, measures, and primitive/kind matrix", () => {
  const baseSeries = loadDocument(path.join(VALID_DIR, "query-section7-series.json"));

  it("enforces field requirements for every aggregation kind", () => {
    for (const agg of ["sum", "avg", "min", "max", "p50", "p90", "p95", "p99"]) {
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", agg, field: "fld_01JD8Q2M9B" }],
        }).valid,
        true,
        `${agg} with FieldId should be valid`
      );
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", agg }],
        }).valid,
        false,
        `${agg} without field should be rejected`
      );
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", agg, field: "actor" }],
        }).valid,
        false,
        `${agg} on non-FieldId should be rejected`
      );
    }

    for (const agg of ["count", "rate"]) {
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", agg }],
        }).valid,
        true
      );
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", agg, field: "fld_01JD8Q2M9B" }],
        }).valid,
        false
      );
    }

    // count_distinct requires field, accepts FieldId, actor/account, or built-in dimension
    assert.equal(
      validator.validateQueryIr({
        ...clone(baseSeries),
        measures: [{ name: "u", agg: "count_distinct" }],
      }).valid,
      false
    );
    for (const field of ["fld_01JD8Q2M9B", "actor", "account", "service"]) {
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "u", agg: "count_distinct", field }],
        }).valid,
        true
      );
    }
  });

  it("rejects malformed formula expressions and malformed where clauses", () => {
    for (const badFormula of [
      "",
      "revenue /",
      "/ orders",
      "revenue ** 2",
      "revenue = orders",
      "sum(revenue)",
      "revenue; orders",
      "()",
      "revenue orders",
    ]) {
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", formula: badFormula }],
        }).valid,
        false,
        `Formula "${badFormula}" should be rejected`
      );
    }

    for (const goodFormula of [
      "revenue / orders",
      "(errors / total) * 100",
      "100 * (errors / (total + 1))",
      "revenue - refunds",
    ]) {
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", formula: goodFormula }],
        }).valid,
        true,
        `Formula "${goodFormula}" should be valid`
      );
    }

    // Malformed where clauses
    for (const badWhere of [
      [],
      "severity >= 17",
      [{ field: "env", op: "eq" }],
      [{ field: "env", op: "eq", value: ["production"] }],
      [{ field: "env", op: "in", value: "production" }],
      [{ field: "env", op: "regex", value: "prod.*" }],
      [{ field: "fld_01JD8Q2M9B", op: "exists", value: "yes" }],
    ]) {
      assert.equal(
        validator.validateQueryIr({
          ...clone(baseSeries),
          measures: [{ name: "m", agg: "count", where: badWhere }],
        }).valid,
        false,
        `Malformed where ${JSON.stringify(badWhere)} should be rejected`
      );
    }
  });

  it("enforces the complete §7 primitive-to-query-kind pairing matrix", () => {
    const queryByKind = {
      scalar: loadDocument(path.join(VALID_DIR, "query-01-scalar.json")),
      series: loadDocument(path.join(VALID_DIR, "query-section7-series.json")),
      breakdown: loadDocument(path.join(VALID_DIR, "query-03-breakdown.json")),
      funnel: loadDocument(path.join(VALID_DIR, "query-04-funnel.json")),
      retention: loadDocument(path.join(VALID_DIR, "query-05-retention.json")),
      distribution: loadDocument(path.join(VALID_DIR, "query-06-distribution.json")),
      rows: loadDocument(path.join(VALID_DIR, "query-07-rows.json")),
      logs: loadDocument(path.join(VALID_DIR, "query-08-logs-ir.json")),
      entities: loadDocument(path.join(VALID_DIR, "query-09-entities.json")),
      entity_timeline: loadDocument(path.join(VALID_DIR, "query-10-entity-timeline.json")),
    };

    const allowedKindsByPrimitive = {
      metric_tile: new Set(["scalar", "series"]),
      timeseries: new Set(["series"]),
      bar: new Set(["breakdown"]),
      funnel: new Set(["funnel"]),
      retention: new Set(["retention"]),
      distribution: new Set(["distribution"]),
      heatmap: new Set(["breakdown"]),
      table: new Set(["breakdown", "rows"]),
      log_stream: new Set(["logs"]),
      entity_list: new Set(["entities"]),
      entity_timeline: new Set(["entity_timeline"]),
      alert_list: new Set(),
      note: new Set(),
    };

    const fixtureByPrimitive = {
      metric_tile: "item-metric-tile-scalar.json",
      timeseries: "item-section7-timeseries.json",
      bar: "item-bar.json",
      funnel: "item-funnel.json",
      retention: "item-retention.json",
      distribution: "item-distribution.json",
      heatmap: "item-heatmap.json",
      table: "item-table-breakdown.json",
      log_stream: "item-log-stream.json",
      entity_list: "item-entity-list.json",
      entity_timeline: "item-entity-timeline.json",
      alert_list: "item-alert-list.json",
      note: "item-note.json",
    };

    for (const [primitive, allowedKinds] of Object.entries(allowedKindsByPrimitive)) {
      const templateItem = loadDocument(
        path.join(VALID_DIR, fixtureByPrimitive[primitive])
      );
      for (const [kind, sampleQuery] of Object.entries(queryByKind)) {
        if (allowedKinds.has(kind)) continue;
        const candidate = clone(templateItem);
        candidate.query = clone(sampleQuery);
        const result = validator.validateItemSpec(candidate);
        assert.equal(
          result.valid,
          false,
          `Expected primitive "${primitive}" to reject query kind "${kind}"`
        );
      }
    }
  });

  it("rejects template_id filters inside persisted log_stream ItemSpec", () => {
    const item = loadDocument(path.join(VALID_DIR, "item-log-stream.json"));
    item.query.filters.push({
      field: "template_id",
      op: "eq",
      value: "18446744073709551615",
    });
    assert.equal(validator.validateItemSpec(item).valid, false);
  });

  it("rejects non-1 spec_version on ItemSpec", () => {
    const item = loadDocument(path.join(VALID_DIR, "item-section7-timeseries.json"));
    assert.equal(validator.validateItemSpec({ ...clone(item), spec_version: 1 }).valid, true);
    assert.equal(validator.validateItemSpec({ ...clone(item), spec_version: 2 }).valid, false);
    assert.equal(validator.validateItemSpec({ ...clone(item), spec_version: "1" }).valid, false);
  });
});

describe("Closed object shapes and source-dependent field references", () => {
  const baseSeries = loadDocument(path.join(VALID_DIR, "query-section7-series.json"));

  it("rejects an unknown root property for every valid query and item shape", () => {
    for (const filename of VALID_QUERIES) {
      const query = loadDocument(path.join(VALID_DIR, filename));
      assert.equal(validator.validateQueryIr({ ...query, unexpected: true }).valid, false, filename);
    }
    for (const filename of VALID_ITEMS) {
      const item = loadDocument(path.join(VALID_DIR, filename));
      assert.equal(validator.validateItemSpec({ ...item, unexpected: true }).valid, false, filename);
      item.config.unexpected = true;
      assert.equal(validator.validateItemSpec(item).valid, false, filename);
    }
  });

  it("matches the registry slot allocator FieldId length and ASCII alphabet", () => {
    for (const suffix of ["a0B9", "A".repeat(64)]) {
      const query = { ...baseSeries, measures: [{ name: "m", agg: "sum", field: `fld_${suffix}` }] };
      assert.equal(validator.validateQueryIr(query).valid, true);
    }
    for (const field of ["fld_abc", "fld_" + "a".repeat(65), "fld_á123", "fld_a-bc", "FLD_1234"]) {
      const query = { ...baseSeries, measures: [{ name: "m", agg: "sum", field }] };
      assert.equal(validator.validateQueryIr(query).valid, false, field);
    }
  });

  it("permits built-in project breakdown dimensions, not registry field references", () => {
    const query = {
      kind: "breakdown",
      source: { scope: "project" },
      measures: [{ name: "total", agg: "count" }],
      group_by: ["service", "severity"],
      sort: { by: "total", direction: "desc" },
      time: { range: "7d" },
    };
    assert.equal(validator.validateQueryIr(query).valid, true);
    assert.equal(validator.validateQueryIr({
      ...query, sort: { by: "fld_example", direction: "asc" },
    }).valid, false);
    const item = loadDocument(path.join(VALID_DIR, "item-heatmap.json"));
    item.query = query;
    item.config = { x: "service", y: "severity" };
    assert.equal(validator.validateItemSpec(item).valid, true);
    item.config.x = "fld_example";
    assert.equal(validator.validateItemSpec(item).valid, false);
  });

  it("allows system ownership only in the shared alert-rule vocabulary, not on items", () => {
    const item = loadDocument(path.join(VALID_DIR, "item-alert-list.json"));
    assert.equal(validator.validateItemSpec(item).valid, true);
    item.ownership.origin = "system";
    assert.equal(validator.validateItemSpec(item).valid, false);
  });

  it("accepts all five named rollup shorthands, but not an unknown shorthand", () => {
    for (const builtin of ["log_count", "error_count", "error_rate", "event_count", "active_actors"]) {
      assert.equal(validator.validateBuiltinRollup({ builtin }).valid, true);
    }
    assert.equal(validator.validateBuiltinRollup({ builtin: "average_duration" }).valid, false);
  });
});

describe("CLI validator script", () => {
  it("exits 0 on valid section 7 examples and representative fixtures", () => {
    const out = execFileSync(
      process.execPath,
      [
        VALIDATE_SCRIPT,
        "--schema",
        "query-ir",
        path.join(VALID_DIR, "query-section7-series.json"),
        path.join(VALID_DIR, "query-08b-logs-wire.json"),
      ],
      { encoding: "utf8" }
    );
    assert.match(out, /PASS .*query-section7-series\.json/);
    assert.match(out, /PASS .*query-08b-logs-wire\.json/);

    const itemOut = execFileSync(
      process.execPath,
      [
        VALIDATE_SCRIPT,
        "--schema",
        "item-spec",
        path.join(VALID_DIR, "item-section7-timeseries.json"),
      ],
      { encoding: "utf8" }
    );
    assert.match(itemOut, /PASS .*item-section7-timeseries\.json/);
  });

  it("exits 1 with formatted errors on invalid fixtures", () => {
    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            VALIDATE_SCRIPT,
            "--schema",
            "item-spec",
            path.join(INVALID_DIR, "28-item-mismatched-primitive-kind.json"),
          ],
          { encoding: "utf8", stdio: "pipe" }
        ),
      (err) => err.status === 1 && /FAIL/.test(String(err.stderr))
    );
  });
});
