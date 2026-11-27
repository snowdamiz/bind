import { describe, expect, it } from "vitest";
import { prepareAnnotations } from "./annotations.ts";
import {
  formatCellValue,
  formatCollapsedSummary,
  formatDurationMs,
  formatQuerySource,
  formatRelativeFreshness,
  formatRowSummary,
  normalizeSampleRows,
} from "./format.ts";
import { DISPLAY_PRIMITIVES, MAX_SAMPLE_ROWS, PRIMITIVE_LABELS, PRIMITIVE_QUERY_KINDS } from "./types.ts";

describe("inspect formatting helpers", () => {
  it("covers all 13 display primitives from section 7", () => {
    expect(DISPLAY_PRIMITIVES).toHaveLength(13);
    for (const primitive of DISPLAY_PRIMITIVES) {
      expect(PRIMITIVE_LABELS[primitive]).toBeTruthy();
      expect(Array.isArray(PRIMITIVE_QUERY_KINDS[primitive])).toBe(true);
    }
    expect(PRIMITIVE_QUERY_KINDS.alert_list).toEqual([]);
    expect(PRIMITIVE_QUERY_KINDS.timeseries).toEqual(["series"]);
  });

  it("caps sample rows at 10 and infers columns in first-seen order", () => {
    const twelveRows = Array.from({ length: 12 }, (_, index) => ({
      ts: `2026-11-26T10:${String(index).padStart(2, "0")}:00Z`,
      service: "checkout",
      revenue: 100 + index,
      ...(index === 2 ? { region: "us-east" } : {}),
    }));

    const table = normalizeSampleRows(twelveRows);
    expect(table.rows).toHaveLength(MAX_SAMPLE_ROWS);
    expect(table.totalProvided).toBe(12);
    expect(table.truncated).toBe(true);
    expect(table.columns.map((c) => c.key)).toEqual(["ts", "service", "revenue", "region"]);
  });

  it("formats query sources for IR, logical SQL, note bindings, and alert rules", () => {
    expect(
      formatQuerySource({
        kind: "ir",
        ir: { kind: "series", source: { event: "evt_01JD8Q2KZZ" } },
      }).label,
    ).toBe("Query IR");

    expect(
      formatQuerySource({
        kind: "logical_sql",
        sql: "SELECT count() FROM order_paid",
      }),
    ).toEqual({
      label: "Logical SQL",
      code: "SELECT count() FROM order_paid",
    });

    expect(
      formatQuerySource({
        kind: "bindings",
        bindings: { revenue: { query: { kind: "scalar" } } },
      }).label,
    ).toBe("Query IR (scalar bindings)");

    expect(
      formatQuerySource({
        kind: "alert_rules",
        rules: ["alr_01JDB2K8P0"],
        states: ["firing", "acknowledged"],
      }).label,
    ).toBe("Alert rule filter");
  });

  it("formats freshness, duration, row summaries, cell values, and collapsed annotations", () => {
    const now = new Date("2026-11-26T12:15:00Z");
    expect(formatRelativeFreshness("2026-11-26T12:10:00Z", now)).toBe("5 minutes ago");
    expect(formatDurationMs(42)).toBe("42 ms");
    expect(formatDurationMs(1420)).toBe("1.42 s");
    expect(formatRowSummary({ fetchedAt: "2026-11-26T12:10:00Z", rowCount: 1240 }, 10)).toBe(
      "10 sampled of 1,240 rows",
    );

    expect(formatCellValue(null)).toBe("—");
    expect(formatCellValue(undefined)).toBe("—");
    expect(formatCellValue(1240.5)).toBe("1,240.5");
    expect(formatCellValue(true)).toBe("true");
    expect(formatCellValue({ ok: 1 })).toBe('{"ok":1}');

    const prepared = prepareAnnotations(
      Array.from({ length: 53 }, (_, i) => ({
        id: `d_${i}`,
        kind: "deploys" as const,
        timestamp: Date.parse("2026-11-26T00:00:00Z") + i * 60_000,
        release: `v1.${i}`,
      })),
    );
    expect(formatCollapsedSummary(prepared)).toBe("+3 more annotations collapsed (3 deploys)");
  });
});
