import type { EChartsOption, SeriesOption } from "echarts";
import type { ChartDrillLink, ChartDrillTargets } from "../../charts/chart";
import { formatNumber, type NumberFormat } from "../../charts/format";
import type { AnnotationChartMarks } from "../../inspect/annotations";

export type TimeSeriesStyle = "line" | "area" | "bar";

export type TimeSeriesAnnotationKind = "deploys" | "alerts" | "parser_changes";

export type TimeSeriesConfig = {
  readonly style: TimeSeriesStyle;
  readonly stack?: boolean;
  readonly y_format?: NumberFormat;
  readonly annotations?: readonly TimeSeriesAnnotationKind[];
};

export type TimeSeriesPoint = {
  /** Epoch milliseconds or ISO-8601 UTC timestamp string. */
  readonly timestamp: number | string;
  /** Bucket value, or null for an unobserved/missing bucket. */
  readonly value: number | null;
  readonly drillDown?: ChartDrillLink;
};

export type TimeSeriesSeries = {
  readonly id: string;
  readonly name: string;
  readonly points: readonly TimeSeriesPoint[];
};

export type TimeSeriesAnnotation = {
  readonly id: string;
  readonly kind: TimeSeriesAnnotationKind;
  readonly timestamp: number | string;
  readonly label: string;
  readonly href?: string | undefined;
};

export type TimeSeriesData = {
  readonly series: readonly TimeSeriesSeries[];
  readonly annotations?: readonly TimeSeriesAnnotation[];
  readonly incidentOverlay?: (AnnotationChartMarks & { fromMs: number; untilMs: number }) | undefined;
};

export type TimeSeriesState =
  | { readonly kind: "loading" }
  | { readonly kind: "empty"; readonly filter: string }
  | { readonly kind: "error"; readonly message: string }
  | { readonly kind: "partial"; readonly data: TimeSeriesData; readonly reason: string }
  | { readonly kind: "stale"; readonly data: TimeSeriesData; readonly lastFetched: string }
  | { readonly kind: "ready"; readonly data: TimeSeriesData };

export type ResolvedAnnotation = {
  readonly id: string;
  readonly kind: TimeSeriesAnnotationKind;
  readonly timestampMs: number;
  readonly iso: string;
  readonly label: string;
  readonly href?: string | undefined;
};

export type TimeDomain = {
  readonly min: number;
  readonly max: number;
  readonly spanMs: number;
  readonly buckets: readonly number[];
};

type NormalizedPoint = readonly [number, number | null, ChartDrillLink?];

type NormalizedSeries = {
  readonly id: string;
  readonly name: string;
  readonly points: readonly NormalizedPoint[];
};

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"] as const;
const FIVE_MINUTES_MS = 5 * 60_000;
const DAY_MS = 24 * 3_600_000;
const SEVEN_DAYS_MS = 7 * DAY_MS;
const HALF_YEAR_MS = 180 * DAY_MS;

const pad2 = (value: number): string => String(value).padStart(2, "0");

export function parseTimestamp(timestamp: number | string): number | null {
  if (typeof timestamp === "number") {
    return Number.isFinite(timestamp) ? timestamp : null;
  }
  const parsed = Date.parse(timestamp);
  return Number.isFinite(parsed) ? parsed : null;
}

export function formatTimeTick(timestampMs: number, spanMs: number): string {
  if (!Number.isFinite(timestampMs)) return "—";
  const date = new Date(timestampMs);
  const hh = pad2(date.getUTCHours());
  const mm = pad2(date.getUTCMinutes());
  const ss = pad2(date.getUTCSeconds());
  const month = MONTHS[date.getUTCMonth()] ?? "Jan";
  const day = date.getUTCDate();
  const year = date.getUTCFullYear();

  if (spanMs <= FIVE_MINUTES_MS) return `${hh}:${mm}:${ss}`;
  if (spanMs <= DAY_MS) return `${hh}:${mm}`;
  if (spanMs <= SEVEN_DAYS_MS) {
    return hh === "00" && mm === "00" ? `${month} ${day}` : `${month} ${day} ${hh}:${mm}`;
  }
  if (spanMs <= HALF_YEAR_MS) return `${month} ${day}`;
  return `${month} ${year}`;
}

export function formatUtcTimestamp(timestampMs: number): string {
  if (!Number.isFinite(timestampMs)) return "—";
  const date = new Date(timestampMs);
  const month = MONTHS[date.getUTCMonth()] ?? "Jan";
  const day = date.getUTCDate();
  const hh = pad2(date.getUTCHours());
  const mm = pad2(date.getUTCMinutes());
  return `${month} ${day}, ${hh}:${mm} UTC`;
}

export function normalizeSeries(
  series: readonly TimeSeriesSeries[],
  alignBuckets: boolean,
): { readonly series: readonly NormalizedSeries[]; readonly domain: TimeDomain | null } {
  const raw = series.map((entry) => {
    const byTimestamp = new Map<number, NormalizedPoint>();
    for (const point of entry.points) {
      const ts = parseTimestamp(point.timestamp);
      if (ts === null) continue;
      const numeric = point.value !== null && Number.isFinite(point.value) ? point.value : null;
      byTimestamp.set(ts, numeric !== null && point.drillDown ? [ts, numeric, point.drillDown] : [ts, numeric]);
    }
    const sorted = [...byTimestamp.values()].sort((a, b) => a[0] - b[0]);
    return { id: entry.id, name: entry.name, map: byTimestamp, sorted };
  });

  const bucketSet = new Set<number>();
  for (const entry of raw) {
    for (const [ts] of entry.sorted) {
      bucketSet.add(ts);
    }
  }

  const buckets = [...bucketSet].sort((a, b) => a - b);
  if (buckets.length === 0) {
    return {
      series: raw.map((entry) => ({ id: entry.id, name: entry.name, points: [] })),
      domain: null,
    };
  }

  const min = buckets[0]!;
  const max = buckets[buckets.length - 1]!;
  const domain: TimeDomain = { min, max, spanMs: Math.max(0, max - min), buckets };

  const normalized: NormalizedSeries[] = raw.map((entry) => ({
    id: entry.id,
    name: entry.name,
    points: alignBuckets
      ? buckets.map((ts) => entry.map.get(ts) ?? [ts, null])
      : entry.sorted,
  }));

  return { series: normalized, domain };
}

export function resolveAnnotations(
  data: TimeSeriesData,
  enabledKinds: readonly TimeSeriesAnnotationKind[] | undefined,
): readonly ResolvedAnnotation[] {
  if (!enabledKinds || enabledKinds.length === 0 || !data.annotations?.length) {
    return [];
  }
  const allowed = new Set(enabledKinds);
  const resolved: ResolvedAnnotation[] = [];
  for (const annotation of data.annotations) {
    if (!allowed.has(annotation.kind)) continue;
    const timestampMs = parseTimestamp(annotation.timestamp);
    if (timestampMs === null) continue;
    resolved.push({
      id: annotation.id,
      kind: annotation.kind,
      timestampMs,
      iso: new Date(timestampMs).toISOString(),
      label: annotation.label,
      href: annotation.href,
    });
  }
  return resolved.sort((a, b) => a.timestampMs - b.timestampMs || a.id.localeCompare(b.id));
}

export function hasPlottablePoints(data: TimeSeriesData): boolean {
  return data.series.some((entry) =>
    entry.points.some((point) => parseTimestamp(point.timestamp) !== null && point.value !== null && Number.isFinite(point.value)),
  );
}

function hasIsolatedPoints(points: readonly NormalizedPoint[]): boolean {
  let observed = 0;
  for (let i = 0; i < points.length; i += 1) {
    const value = points[i]?.[1] ?? null;
    if (value === null) continue;
    observed += 1;
    const prevNull = i === 0 || (points[i - 1]?.[1] ?? null) === null;
    const nextNull = i === points.length - 1 || (points[i + 1]?.[1] ?? null) === null;
    if (prevNull && nextNull) return true;
  }
  return observed <= 1;
}

export function describeTimeSeries(data: TimeSeriesData, config: TimeSeriesConfig): string {
  const format = config.y_format ?? "number";
  const { series, domain } = normalizeSeries(data.series, Boolean(config.stack) || config.style === "bar");
  const modeLabel =
    config.style === "bar"
      ? config.stack
        ? "Stacked bar time series"
        : "Bar time series"
      : config.style === "area"
        ? config.stack
          ? "Stacked area time series"
          : "Area time series"
        : config.stack
          ? "Stacked line time series"
          : "Line time series";

  if (!domain || series.length === 0) {
    return `${modeLabel} with no plottable points.`;
  }

  const summaries = series.map((entry) => {
    const values = entry.points
      .map(([, value]) => value)
      .filter((value): value is number => value !== null);
    if (values.length === 0) {
      return `${entry.name}: no data`;
    }
    const latest = values[values.length - 1]!;
    const min = Math.min(...values);
    const max = Math.max(...values);
    return `${entry.name}: latest ${formatNumber(latest, format)} (range ${formatNumber(min, format)} to ${formatNumber(max, format)})`;
  });

  const range = `${formatUtcTimestamp(domain.min)} to ${formatUtcTimestamp(domain.max)}`;
  const annotations = resolveAnnotations(data, config.annotations);
  const annotationText =
    annotations.length > 0
      ? ` Annotations: ${annotations.map((a) => `${a.label} at ${formatUtcTimestamp(a.timestampMs)}`).join(", ")}.`
      : "";

  return `${modeLabel} from ${range}. ${summaries.join("; ")}.${annotationText}`;
}

export function buildTimeSeriesOption(data: TimeSeriesData, config: TimeSeriesConfig): EChartsOption {
  return buildTimeSeriesPlot(data, config).option;
}

export function buildTimeSeriesPlot(data: TimeSeriesData, config: TimeSeriesConfig): {
  option: EChartsOption;
  targets: ChartDrillTargets | undefined;
} {
  const stacked = Boolean(config.stack);
  const isBar = config.style === "bar";
  const isArea = config.style === "area";
  const { series, domain } = normalizeSeries(data.series, stacked || isBar);
  const incidentOverlay = config.annotations?.includes("alerts") ? data.incidentOverlay : undefined;
  const incidentAxis = incidentOverlay && {
    min: Math.min(incidentOverlay.fromMs, domain?.min ?? Infinity),
    max: Math.max(incidentOverlay.untilMs, domain?.max ?? -Infinity),
  };
  const spanMs = incidentAxis ? incidentAxis.max - incidentAxis.min : domain?.spanMs ?? 0;
  const annotations = resolveAnnotations(data, config.annotations);
  const showLegend = series.length > 1;
  const leftPadding = config.y_format === "currency_usd" ? 84 : 68;
  const topPadding = annotations.length > 0 ? 30 : 16;
  const bottomPadding = showLegend ? 52 : 30;

  const pointMarks = annotations
    .filter((annotation) => !incidentOverlay || annotation.kind !== "alerts")
    .map((annotation) => ({ name: annotation.label, xAxis: annotation.timestampMs }));
  const lineData = [...pointMarks, ...(incidentOverlay?.markLine?.data ?? [])];
  const markLine =
    lineData.length > 0
      ? {
          silent: true,
          symbol: ["none", "none"] as [string, string],
          lineStyle: { type: "dashed" as const, width: 1 },
          label: {
            show: true,
            position: "insideEndTop" as const,
            formatter: "{b}",
            fontSize: 11,
          },
          data: lineData,
        }
      : undefined;

  const markArea = incidentOverlay?.markArea;
  const annotationMarks = { ...(markLine && { markLine }), ...(markArea && { markArea }) };
  const chartSeries: SeriesOption[] = series.map((entry, index) => {
    const marks = index === 0 ? annotationMarks : {};
    const stackProp = stacked ? { stack: "total" } : {};
    const linked = entry.points.some(([, , link]) => link !== undefined);
    const data = entry.points.map(([ts, value, link]) => link ? { value: [ts, value], cursor: "pointer" } : [ts, value]);
    const cursor = linked ? { cursor: "default" } : {};

    if (isBar) {
      return {
        id: entry.id,
        name: entry.name,
        type: "bar",
        ...stackProp,
        ...cursor,
        barMaxWidth: 28,
        emphasis: { focus: "series" },
        data,
        ...marks,
      };
    }

    return {
      id: entry.id,
      name: entry.name,
      type: "line",
      ...stackProp,
      ...cursor,
      smooth: false,
      connectNulls: false,
      showSymbol: linked || hasIsolatedPoints(entry.points),
      symbolSize: 5,
      lineStyle: { width: 2 },
      ...(isArea ? { areaStyle: { opacity: stacked ? 0.35 : 0.2 } } : {}),
      emphasis: { focus: "series" },
      data,
      ...marks,
    };
  });

  const hasNegative = series.some((entry) =>
    entry.points.some(([, value]) => value !== null && value < 0),
  );

  const option: EChartsOption = {
    useUTC: true,
    grid: {
      left: leftPadding,
      right: 20,
      top: topPadding,
      bottom: bottomPadding,
    },
    ...(showLegend
      ? {
          legend: {
            show: true,
            bottom: 2,
            left: 0,
            itemWidth: 12,
            itemHeight: isBar ? 8 : 3,
            icon: isBar ? "roundRect" : "rect",
          },
        }
      : {}),
    xAxis: {
      type: "time",
      ...incidentAxis,
      ...(isBar ? { boundaryGap: ["4%", "4%"] as [string, string] } : { boundaryGap: [0, 0] as [number, number] }),
      splitNumber: 5,
      axisLabel: {
        hideOverlap: true,
        formatter: (value: number) => formatTimeTick(value, spanMs),
      },
    },
    yAxis: {
      type: "value",
      ...(!hasNegative && (isBar || stacked) ? { min: 0 } : {}),
    },
    tooltip: {
      trigger: "axis",
      axisPointer: {
        type: isBar ? "shadow" : "line",
      },
    },
    series: chartSeries,
  };
  const targets = series.some((entry) => entry.points.some(([, , link]) => link !== undefined))
    ? series.map((entry) => entry.points.map(([, , link]) => link)) : undefined;
  return { option, targets };
}
