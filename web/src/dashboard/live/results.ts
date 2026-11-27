import {
  fetchDashboardQuery, isLiveQuery, type DistributionResult, type EventRowsResult, type GroupedResult, type QueryCell, type QueryRow,
  type EntitiesResult, type FunnelResult, type RetentionResult, type ScalarResult, type TimelineResult,
} from "../../api/dashboard.ts";
import { dateTime } from "../../lib/when.ts";
import type { ResolvedItemRenderData } from "../builder/item-renderer.tsx";
import type { ItemSpec } from "../builder/spec.ts";
import { isDecimalText } from "../charts/format.ts";
import type { EffectiveItemRequest, QueryExecutionEntry } from "../controls/index.ts";
import type { DrillDownProject } from "../inspect/drill-down.ts";
import type { DistributionData, DistributionState } from "../primitives/distribution/index.tsx";
import type { EntityListState, EntityValue } from "../primitives/entity_list/entity-list.tsx";
import type { FunnelData, FunnelState, FunnelStep, FunnelSteps } from "../primitives/funnel/funnel.tsx";
import type { RetentionCohort, RetentionState } from "../primitives/retention/retention.tsx";
import type { TableColumn, TableProps } from "../primitives/table/table.tsx";
import type { TimeSeriesPoint, TimeSeriesSeries } from "../primitives/timeseries/index.ts";
import { readLogHistory, type LogHistoryResult } from "./logs.ts";
import { liveDrillDown, type DrillDestination } from "./drill-down.ts";
import { barDrillDown, seriesBucketStart, seriesDrillDown, type ChartDrillDown } from "./chart-drill-down.ts";

export type ItemResult =
  | ScalarResult
  | GroupedResult
  | DistributionResult
  | EventRowsResult
  | TimelineResult
  | RetentionResult
  | FunnelResult
  | EntitiesResult
  | LogHistoryResult
  | { kind: "sparkline"; value: ScalarResult; buckets: GroupedResult };

export type ItemEntry = QueryExecutionEntry<ItemResult>;

type ScalarRows = Pick<ScalarResult, "kind" | "current" | "previous">;
type GroupedRows = Pick<GroupedResult, "kind" | "rows" | "measures" | "group_by" | "window" | "interval_seconds">;
type TableRows = Pick<EventRowsResult, "kind" | "rows" | "sort" | "window">;
type DistributionRows = Pick<DistributionResult, "kind" | "current" | "previous" | "percentiles">;
type RetentionRows = Pick<RetentionResult, "kind" | "current" | "previous">;
type FunnelRows = Pick<FunnelResult, "kind" | "current" | "previous" | "steps" | "group_by">;
type EntityRows = Pick<EntitiesResult, "kind" | "rows" | "measures" | "compared">;
export type ItemRenderResult = ScalarRows | GroupedRows | TableRows | DistributionRows | RetentionRows | FunnelRows | EntityRows
  | { kind: "sparkline"; value: ScalarRows; buckets: GroupedRows };

export async function executeItem(options: {
  project: string;
  request: EffectiveItemRequest;
  csrfToken: string;
  signal: AbortSignal;
  sparkline?: boolean | undefined;
  followLogs?: boolean | undefined;
}): Promise<ItemResult> {
  const { query, primitive } = options.request;
  if (query.kind === "logs") {
    return readLogHistory(options.project, query, options.followLogs === true, options.csrfToken, options.signal);
  }
  if (!isLiveQuery(query)) throw new Error("This query is not available on live dashboards yet.");
  if (query.kind !== "series" || primitive !== "metric_tile") {
    return fetchDashboardQuery({ ...options, query });
  }
  const { group_by: _groups, limit: _limit, ...ungrouped } = query;
  const { interval: _interval, ...time } = ungrouped.time;
  // The period aggregate must come from ClickHouse, even for rates and percentiles.
  const value = await fetchDashboardQuery({ ...options, query: { ...ungrouped, kind: "scalar", time } });
  if (value.kind !== "scalar") throw new Error("Unexpected period aggregate.");
  if (options.sparkline === false) return value;
  options.signal.throwIfAborted();
  const buckets = await fetchDashboardQuery({ ...options, query: ungrouped });
  if (buckets.kind !== "series") throw new Error("Unexpected sparkline results.");
  return { kind: "sparkline", value, buckets };
}

export function fetchedLabel(data: ItemResult): string {
  const ms = data.kind === "sparkline" ? Math.min(data.value.queried_at_ms, data.buckets.queried_at_ms) : data.queried_at_ms;
  return dateTime(new Date(ms));
}

function number(value: QueryCell | undefined): number | null {
  if (typeof value !== "number" && !isDecimalText(value)) {
    return null;
  }
  const numeric = Number(value);
  return Number.isFinite(numeric) ? numeric : null;
}

function label(value: QueryCell | undefined): string {
  return value === null || value === undefined ? "(missing)" : String(value);
}

const bucketPattern = /^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z?$/;

function bucketTime(cell: QueryCell | undefined): number | null {
  if (typeof cell !== "string" || !bucketPattern.test(cell)) return null;
  const utc = cell.replace(" ", "T");
  const time = Date.parse(utc.endsWith("Z") ? utc : utc + "Z");
  return Number.isFinite(time) ? time : null;
}

function lineSeries(grouped: GroupedRows, drillDown?: ChartDrillDown): TimeSeriesSeries[] {
  const lines = new Map<string, { id: string; name: string; points: TimeSeriesPoint[] }>();
  for (const row of grouped.rows) {
    const bucket = seriesBucketStart(row.bucket);
    if (bucket === null) continue;
    const timestamp = Number(bucket / 1_000_000n);
    const group = grouped.group_by.map((_, index) => row[`g${index}`]);
    const destination = drillDown ? seriesDrillDown(drillDown, row, bucket) : undefined;
    for (const [index, name] of grouped.measures.entries()) {
      const id = JSON.stringify([index, row.period, ...group]);
      let line = lines.get(id);
      if (!line) {
        const suffix = (row.period === 1 ? " (previous)" : "");
        const caption = [name, ...group.map(label)].join(" · ") + suffix;
        line = { id, name: caption, points: [] };
        lines.set(id, line);
      }
      const value = number(row[`m${index}`]);
      const link = value !== null && destination
        ? { href: destination.href, label: `${destination.label} · ${line.name} · ${destination.time}` } : undefined;
      line.points.push({ timestamp, value, ...(link ? { drillDown: link } : {}) });
    }
  }
  return [...lines.values()];
}

function metricValue(cell: string | null | undefined) {
  return exactInteger(cell) ?? (isDecimalText(cell) ? cell : null);
}

function metric(
  item: Extract<ItemSpec, { primitive: "metric_tile" }>,
  data: ItemRenderResult,
  filter: string,
): ResolvedItemRenderData {
  if (data.kind !== "scalar" && data.kind !== "sparkline") return { metric_tile: { kind: "error", message: "Missing period aggregate." } };
  const read = data.kind === "sparkline" ? data.value : data;
  const name = item.query.measures[0]?.name ?? "";
  const value = metricValue(read.current[name]);
  if (value === null) return { metric_tile: { kind: "empty", filter } };
  const previousValue = metricValue(read.previous?.[name]);
  const previous = previousValue === null ? { kind: "unavailable" as const } : { kind: "available" as const, value: previousValue };
  if (data.kind === "scalar") return { metric_tile: { kind: "ready", result: { kind: "scalar", value, previous } } };
  const points = data.buckets.rows.flatMap((row) => {
    const time = bucketTime(row.bucket);
    return row.period === 1 || time === null ? [] : [{ label: dateTime(new Date(time)), value: number(row.m0) }];
  });
  return { metric_tile: { kind: "ready", result: { kind: "series", value, previous, points } } };
}

function breakdown(
  item: Extract<ItemSpec, { primitive: "heatmap" | "table" }>,
  data: GroupedRows,
  filter: string,
  rowHref?: (row: QueryRow) => DrillDestination | null,
): ResolvedItemRenderData {
  const current = data.rows.filter((row) => row.period !== 1);
  switch (item.primitive) {
    case "heatmap": {
      const { x, y } = item.config;
      const xi = data.group_by.indexOf(x);
      const yi = data.group_by.indexOf(y);
      const rows = current.filter((row) => !row.is_other).map((row) => ({
        keys: [label(row[`d${xi}`]), label(row[`d${yi}`])] as const,
        value: number(row.m0),
      }));
      if (xi < 0 || yi < 0) return { heatmap: { kind: "error", message: "The query did not return both dimensions." } };
      if (rows.length === 0) return { heatmap: { kind: "empty", filter } };
      return { heatmap: { kind: "ready", data: {
        dimensions: [
          { field: x, label: x, values: [...new Set(rows.map((row) => row.keys[0]))] },
          { field: y, label: y, values: [...new Set(rows.map((row) => row.keys[1]))] },
        ],
        rows,
      } } };
    }
    case "table": {
      const rows = current.map((row) => Object.fromEntries([
        ...data.group_by.map((field, index) => [field, row.is_other ? (index === 0 ? "Other" : null) : row[`d${index}`]]),
        ...data.measures.map((name, index) => [name, row[`m${index}`]]),
      ]));
      const source = rowHref ? new Map(rows.map((row, index) => [row, current[index]!])) : undefined;
      return tableResult(item, rows, filter, undefined, source && rowHref ? (row) => {
        const raw = source.get(row);
        return raw ? rowHref(raw) : null;
      } : undefined);
    }
  }
}

function barResult(data: GroupedRows, filter: string, drillDown?: ChartDrillDown): ResolvedItemRenderData {
  const current = data.rows.filter((row) => row.period !== 1);
  const items = current.flatMap((row) => {
    const value = number(row.m0);
    if (row.is_other || value === null) return [];
    const group = label(row.d0);
    const destination = drillDown
      ? barDrillDown(drillDown, row, data.group_by.map((_, index) => label(row[`d${index}`])).join(" · ")) : undefined;
    return [{ label: group, value, ...(destination ? { drillDown: destination } : {}) }];
  });
  const remainder = number(current.find((row) => row.is_other)?.m0);
  if (items.length === 0 && remainder === null) return { bar: { kind: "empty", filter } };
  return { bar: { kind: "ready", data: { items, other: remainder === null ? null : { value: remainder } } } };
}

function exactInteger(value: unknown): bigint | null {
  if (typeof value === "number") return Number.isSafeInteger(value) ? BigInt(value) : null;
  return typeof value === "string" && /^-?(0|[1-9]\d{0,38})$/.test(value) ? BigInt(value) : null;
}

function tableResult(
  item: Extract<ItemSpec, { primitive: "table" }>,
  rows: readonly Record<string, unknown>[],
  filter: string,
  wire?: TableRows,
  rowHref?: TableProps<Record<string, unknown>>["rowHref"],
): ResolvedItemRenderData {
  if (!rows.length) return { table: { state: { kind: "empty", reason: filter } } };
  const columns = item.config.columns.map<TableColumn<Record<string, unknown>>>((column) => {
    const key = column.key;
    const name = column.label ?? key;
    if (wire && key === "ts") {
      return {
        id: key, label: name, kind: "text",
        value(row) {
          const ns = exactInteger(row[key]);
          const timestamp = ns === null ? null : new Date(Number(ns / 1_000_000n));
          return timestamp && !Number.isNaN(timestamp.getTime()) ? timestamp.toISOString() : null;
        },
        sortValue: (row) => exactInteger(row[key]),
      };
    }
    const canFormat = rows.every((row) => {
      const raw = row[key];
      return raw === undefined || raw === null || (typeof raw === "string" || typeof raw === "number")
        && number(raw) !== null && (!/^-?\d+$/.test(String(raw)) || Number.isSafeInteger(Number(raw)));
    });
    if (column.format && canFormat) {
      return { id: key, label: name, kind: "number", format: column.format,
        value: (row) => typeof row[key] === "number" || typeof row[key] === "string" ? number(row[key]) : null };
    }
    const numericText = wire && rows.every((row) => row[key] == null || exactInteger(row[key]) !== null);
    return {
      id: key, label: name, kind: "text",
      value: (row) => row[key] == null ? null : String(row[key]),
      ...(numericText ? { sortValue: (row: Record<string, unknown>) => exactInteger(row[key]) } : {}),
    };
  });
  return { table: {
    state: { kind: "ready", rows }, columns,
    rowHref,
    ...(wire ? {
      orderedBy: { column: wire.sort.field, direction: wire.sort.direction === "asc" ? "ascending" : "descending" },
      pageSize: 50,
    } : {}),
  } };
}

export function resolveNote(
  item: Extract<ItemSpec, { primitive: "note" }>,
  read: (binding: string) => ScalarRows | "loading" | "failed",
): ResolvedItemRenderData {
  const values: Record<string, number | null> = {};
  let failed = false;
  for (const [name, binding] of Object.entries(item.config.bindings ?? {})) {
    const result = read(name);
    if (result === "loading") return { note: { kind: "loading" } };
    if (result === "failed") {
      failed = true;
      values[name] = null;
    } else {
      values[name] = number(result.current[binding.measure ?? binding.query.measures[0]?.name ?? ""]);
    }
  }
  return { note: failed
    ? { kind: "partial", values, reason: "Some values could not be loaded." }
    : { kind: "ready", values } };
}

export function resolveLiveItem(
  item: ItemSpec,
  entry: (id: string) => ItemEntry | undefined,
  filter: string,
  project?: DrillDownProject,
): ResolvedItemRenderData {
  if (item.primitive === "note") return resolveNote(item, (name) => {
    const result = entry(`${item.id}:${name}`);
    if (!result || result.status === "loading") return "loading";
    return result.status === "ready" && result.data.kind === "scalar" ? result.data : "failed";
  });
  const result = entry(item.id);
  const state = !result || result.status === "loading"
    ? { kind: "loading" as const }
    : result.status === "error" ? { kind: "error" as const, message: result.message } : null;
  if (state) {
    switch (item.primitive) {
      case "bar": return { bar: state };
      case "distribution": return { distribution: state };
      case "log_stream": return { log_stream: state };
      case "entity_timeline": return { entity_timeline: state };
      case "retention": return { retention: state };
      case "funnel": return { funnel: state };
      case "entity_list": return { entity_list: state };
      case "heatmap": return { heatmap: state };
      case "metric_tile": return { metric_tile: state };
      case "timeseries": return { timeseries: state };
      case "table": return { table: { state } };
      default: return {};
    }
  }
  if (result?.status !== "ready") return {};
  const { data, request } = result;
  if (data.kind === "logs" || data.kind === "entity_timeline") return {};
  return resolveItemResult(item, data, filter, project ? { project, query: request.query } : undefined);
}

export function resolveItemResult(
  item: ItemSpec,
  data: ItemRenderResult,
  filter: string,
  live?: { project: DrillDownProject; query: EffectiveItemRequest["query"] },
): ResolvedItemRenderData {
  if (item.primitive === "metric_tile") return metric(item, data, filter);
  if (item.primitive === "distribution" && data.kind === "distribution") {
    return { distribution: distribution(data, filter) };
  }
  if (item.primitive === "retention" && data.kind === "retention") {
    return { retention: retention(data, item.query.periods, filter) };
  }
  if (item.primitive === "funnel" && data.kind === "funnel") {
    return { funnel: funnel(data, filter) };
  }
  if (item.primitive === "entity_list" && data.kind === "entities") {
    return { entity_list: entities(data, filter) };
  }
  if (item.primitive === "table" && data.kind === "rows") {
    const link = item.config.row_link ?? item.link;
    const source = link && live ? new Map<Record<string, unknown>, QueryRow>(data.rows.map((row) => [row, row])) : undefined;
    return tableResult(item, data.rows, filter, data, source && link && live ? (row) => {
      const raw = source.get(row);
      return raw ? liveDrillDown(live.project, link, live.query, raw, [], data.window) : null;
    } : undefined);
  }
  if (item.primitive === "timeseries" && data.kind === "series") {
    const drillDown = item.link && live ? { ...live, link: item.link, result: data } : undefined;
    const series = lineSeries(data, drillDown);
    return { timeseries: series.length === 0 ? { kind: "empty", filter } : { kind: "ready", data: { series } } };
  }
  if (item.primitive === "bar" && data.kind === "breakdown") {
    const drillDown = item.link && live ? { ...live, link: item.link, result: data } : undefined;
    return barResult(data, filter, drillDown);
  }
  if ((item.primitive === "heatmap" || item.primitive === "table") && data.kind === "breakdown") {
    const link = item.primitive === "table" ? item.config.row_link ?? item.link : undefined;
    return breakdown(item, data, filter, link && live ? (row) =>
      liveDrillDown(live.project, link, live.query, row, data.group_by, data.window) : undefined);
  }
  return {};
}

function distribution(result: DistributionRows, filter: string): DistributionState {
  const { current, previous, percentiles } = result;
  if (current.sample_count === 0 && !previous?.sample_count) {
    return {
      kind: "empty", filter: current.missing_count || previous?.missing_count
        ? "The matching records do not contain numeric values for this field."
        : filter,
    };
  }
  const period = (slice: typeof current): Omit<DistributionData, "previous"> => ({
    buckets: slice.histogram.map(([lower, upper, count]) => ({ lower, upper, count })),
    quantiles: slice.quantiles.flatMap((value, index) => {
      const percentile = percentiles[index];
      return percentile === undefined ? [] : [{ percentile, value }];
    }),
    sampleCount: slice.sample_count,
    missingCount: slice.missing_count,
  });
  return {
    kind: "ready",
    data: { ...period(current), ...(previous ? { previous: period(previous) } : {}) },
  };
}

function retention(result: RetentionRows, periods: number, filter: string): RetentionState {
  function cohorts(cells: RetentionRows["current"]): RetentionCohort[] {
    const byStart = new Map<string, (number | null)[]>();
    for (const cell of cells) {
      let values = byStart.get(cell.cohort_start);
      if (!values) {
        values = Array.from({ length: periods }, () => null);
        byStart.set(cell.cohort_start, values);
      }
      if (cell.period_index < periods) {
        values[cell.period_index] = cell.returning_entities / cell.cohort_size;
      }
    }
    return [...byStart].map(([start, values]) => ({
      label: start.includes(" ") ? start.slice(0, 16) + " UTC" : start,
      values,
    }));
  }
  const current = cohorts(result.current);
  const previous = result.previous === null ? null : cohorts(result.previous);
  return current.length || previous?.length
    ? { kind: "ready", cohorts: current, ...(previous === null ? {} : { previous }) }
    : { kind: "empty", filter };
}

function funnel(result: FunnelRows, filter: string): FunnelState {
  function period(rows: FunnelRows["current"]): FunnelData | null {
    const groups = new Map<QueryCell, FunnelStep[]>();
    for (const row of rows) {
      const name = result.steps[row.step - 1];
      if (name === undefined) continue;
      const key = row.d0 ?? null;
      const steps = groups.get(key) ?? [];
      steps.push({ label: name, count: row.entities });
      groups.set(key, steps);
    }
    const reached = [...groups].flatMap(([key, [first, ...rest]]) => first && first.count > 0 ? [{
      label: key === "" ? "(empty)" : label(key),
      steps: [first, ...rest] satisfies FunnelSteps,
    }] : []);
    const [first, ...rest] = reached;
    if (!first) return null;
    const field = result.group_by[0];
    return field ? { kind: "breakdown", field, groups: [first, ...rest] } : { kind: "total", steps: first.steps };
  }
  const data = period(result.current);
  const previous = result.previous === null ? null : period(result.previous);
  if (data) return { kind: "ready", data, ...(result.previous === null ? {} : { previous }) };
  if (previous) return { kind: "ready", data: null, previous };
  return { kind: "empty", filter };
}

function entities(result: EntityRows, filter: string): EntityListState {
  function measure(value: QueryCell | undefined): EntityValue {
    return typeof value === "string" ? exactInteger(value) ?? number(value) : number(value);
  }
  function seenAt(value: QueryCell | undefined): EntityValue {
    const timestamp = bucketTime(value);
    return timestamp === null ? null : new Date(timestamp).toISOString().replace("T", " ").replace("Z", " UTC");
  }
  const rows = result.rows.flatMap((row, index) => {
    if (typeof row.entity_value !== "string") return [];
    const measures = Object.fromEntries(result.measures.map((name, i) => [name, measure(row["m" + i])]));
    return [{
      id: row.entity_value, rank: index + 1,
      measures: { first_seen: seenAt(row.first_seen), last_seen: seenAt(row.last_seen), ...measures },
      ...(result.compared ? {
        previous: Object.fromEntries(result.measures.map((name, i) => [name, measure(row["pm" + i])])),
      } : {}),
    }];
  });
  return rows.length ? { kind: "ready", rows } : { kind: "empty", filter };
}
