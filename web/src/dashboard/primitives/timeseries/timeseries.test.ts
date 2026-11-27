import { describe, expect, it } from "vitest";
import {
  buildTimeSeriesOption,
  describeTimeSeries,
  formatTimeTick,
  formatUtcTimestamp,
  hasPlottablePoints,
  normalizeSeries,
  resolveAnnotations,
  type TimeSeriesData,
} from "./option";

const BASE = Date.UTC(2026, 10, 26, 8, 0, 0);
const HOUR = 3_600_000;
const DAY = 24 * HOUR;

const multiSeriesData: TimeSeriesData = {
  series: [
    {
      id: "web",
      name: "Web",
      points: [
        { timestamp: BASE + 2 * HOUR, value: 410 },
        { timestamp: BASE, value: 320 },
        { timestamp: BASE + HOUR, value: 360 },
      ],
    },
    {
      id: "mobile",
      name: "Mobile",
      points: [
        { timestamp: BASE, value: 180 },
        { timestamp: BASE + 2 * HOUR, value: 240 },
      ],
    },
  ],
  annotations: [
    { id: "ann_2", kind: "alerts", timestamp: BASE + 2 * HOUR, label: "Latency spike" },
    { id: "ann_1", kind: "deploys", timestamp: BASE + HOUR, label: "v2.14.0" },
    { id: "ann_3", kind: "parser_changes", timestamp: BASE + 90 * 60_000, label: "order.paid v3" },
  ],
};

describe("timeseries time ticks", () => {
  it("formats UTC ticks across sub-5m, intraday, multi-day, multi-week, and multi-year spans", () => {
    const instant = Date.UTC(2026, 10, 26, 14, 5, 9);
    const midnight = Date.UTC(2026, 10, 26, 0, 0, 0);

    expect(formatTimeTick(instant, 2 * 60_000)).toBe("14:05:09");
    expect(formatTimeTick(instant, 12 * HOUR)).toBe("14:05");
    expect(formatTimeTick(instant, 3 * DAY)).toBe("Nov 26 14:05");
    expect(formatTimeTick(midnight, 3 * DAY)).toBe("Nov 26");
    expect(formatTimeTick(instant, 30 * DAY)).toBe("Nov 26");
    expect(formatTimeTick(instant, 400 * DAY)).toBe("Nov 2026");
    expect(formatTimeTick(Number.NaN, HOUR)).toBe("—");
    expect(formatUtcTimestamp(instant)).toBe("Nov 26, 14:05 UTC");
  });
});

describe("timeseries option builder", () => {
  it("builds multi-series lines with UTC time axis, legend, and filtered deploy annotations", () => {
    const option = buildTimeSeriesOption(multiSeriesData, {
      style: "line",
      y_format: "number",
      annotations: ["deploys"],
    });

    expect(option.useUTC).toBe(true);
    expect(option.legend).toMatchObject({ show: true });
    expect(option.xAxis).toMatchObject({ type: "time", boundaryGap: [0, 0] });

    const series = option.series as Array<Record<string, unknown>>;
    expect(series).toHaveLength(2);
    expect(series[0]).toMatchObject({
      id: "web",
      name: "Web",
      type: "line",
      connectNulls: false,
      showSymbol: false,
      data: [
        [BASE, 320],
        [BASE + HOUR, 360],
        [BASE + 2 * HOUR, 410],
      ],
    });
    expect(series[0]?.["areaStyle"]).toBeUndefined();
    expect(series[0]?.["stack"]).toBeUndefined();
    expect(series[0]?.["markLine"]).toMatchObject({
      silent: true,
      data: [{ name: "v2.14.0", xAxis: BASE + HOUR }],
    });
    expect(series[1]?.["markLine"]).toBeUndefined();
  });

  it("builds area charts with currency formatting and hides legend for a single series", () => {
    const single: TimeSeriesData = {
      series: [
        {
          id: "rev",
          name: "Revenue",
          points: [
            { timestamp: "2026-11-24T00:00:00Z", value: 1200 },
            { timestamp: "2026-11-25T00:00:00Z", value: 1850 },
            { timestamp: "2026-11-26T00:00:00Z", value: 1620 },
          ],
        },
      ],
    };

    const option = buildTimeSeriesOption(single, {
      style: "area",
      y_format: "currency_usd",
    });

    expect(option.legend).toBeUndefined();
    expect(option.grid).toMatchObject({ left: 84 });
    const series = option.series as Array<Record<string, unknown>>;
    expect(series[0]).toMatchObject({
      type: "line",
      areaStyle: { opacity: 0.2 },
    });
  });

  it("builds stacked bars with unified time bucket alignment and zero-based y axis", () => {
    const option = buildTimeSeriesOption(multiSeriesData, {
      style: "bar",
      stack: true,
      y_format: "number",
    });

    expect(option.xAxis).toMatchObject({ type: "time", boundaryGap: ["4%", "4%"] });
    expect(option.yAxis).toMatchObject({ type: "value", min: 0 });
    expect(option.tooltip).toMatchObject({ trigger: "axis", axisPointer: { type: "shadow" } });

    const series = option.series as Array<Record<string, unknown>>;
    expect(series).toHaveLength(2);
    expect(series[0]).toMatchObject({ type: "bar", stack: "total" });
    expect(series[1]).toMatchObject({
      type: "bar",
      stack: "total",
      data: [
        [BASE, 180],
        [BASE + HOUR, null],
        [BASE + 2 * HOUR, 240],
      ],
    });
  });

  it("reveals symbols for isolated points and preserves nulls across gaps", () => {
    const gapped: TimeSeriesData = {
      series: [
        {
          id: "p95",
          name: "p95",
          points: [
            { timestamp: BASE, value: 120 },
            { timestamp: BASE + HOUR, value: null },
            { timestamp: BASE + 2 * HOUR, value: 145 },
          ],
        },
      ],
    };

    const option = buildTimeSeriesOption(gapped, { style: "line", y_format: "duration_ms" });
    const series = option.series as Array<Record<string, unknown>>;
    expect(series[0]).toMatchObject({
      showSymbol: true,
      connectNulls: false,
      data: [
        [BASE, 120],
        [BASE + HOUR, null],
        [BASE + 2 * HOUR, 145],
      ],
    });
  });

  it("filters and sorts annotations deterministically and builds accessible descriptions", () => {
    const resolved = resolveAnnotations(multiSeriesData, ["alerts", "deploys"]);
    expect(resolved.map((entry) => entry.id)).toEqual(["ann_1", "ann_2"]);

    const summary = describeTimeSeries(multiSeriesData, {
      style: "bar",
      stack: true,
      y_format: "number",
      annotations: ["deploys"],
    });
    expect(summary).toContain("Stacked bar time series from Nov 26, 08:00 UTC to Nov 26, 10:00 UTC.");
    expect(summary).toContain("Web: latest 410 (range 320 to 410)");
    expect(summary).toContain("Mobile: latest 240 (range 180 to 240)");
    expect(summary).toContain("Annotations: v2.14.0 at Nov 26, 09:00 UTC.");
  });

  it("handles empty or non-finite series safely", () => {
    const emptyData: TimeSeriesData = {
      series: [
        {
          id: "bad",
          name: "Empty",
          points: [
            { timestamp: "not-a-date", value: 10 },
            { timestamp: BASE, value: Number.NaN },
            { timestamp: BASE + HOUR, value: null },
          ],
        },
      ],
    };

    expect(hasPlottablePoints(emptyData)).toBe(false);
    expect(normalizeSeries(emptyData.series, true).domain?.buckets).toEqual([BASE, BASE + HOUR]);
    expect(describeTimeSeries(emptyData, { style: "line" })).toContain("Empty: no data");
  });
});
