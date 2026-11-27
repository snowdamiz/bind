import type { GroupedResult, QueryCell, QueryRow, ReadWindow } from "../../api/dashboard.ts";
import { formatInstant, parseSignedInstant } from "../../logs/time.ts";
import type { QueryIr } from "../controls/query-ir.ts";
import type { DrillDownProject, ItemLink } from "../inspect/drill-down.ts";
import { liveDrillDown } from "./drill-down.ts";

const NS_PER_SECOND = 1_000_000_000n;

type GroupedRead = Pick<GroupedResult, "group_by" | "window" | "interval_seconds">;

export type ChartDrillDown = {
  project: DrillDownProject;
  link: ItemLink;
  query: QueryIr;
  result: GroupedRead;
};

export function seriesBucketStart(value: QueryCell | undefined): bigint | null {
  if (typeof value !== "string") return null;
  const utc = value.replace(" ", "T");
  return parseSignedInstant(utc.endsWith("Z") ? utc : `${utc}Z`);
}

function seriesWindow(result: GroupedRead, bucketStart: bigint, period: QueryCell | undefined): ReadWindow | undefined {
  if (!result.window || !result.interval_seconds || (period !== 0 && period !== 1)) return undefined;
  const from = BigInt(result.window.from_ns);
  const until = BigInt(result.window.until_ns);
  const bucketEnd = bucketStart + BigInt(result.interval_seconds) * NS_PER_SECOND;
  const start = bucketStart > from ? bucketStart : from;
  const end = bucketEnd < until ? bucketEnd : until;
  if (start >= end) return undefined;

  // Series SQL shifts previous-period events forward before bucketing them.
  const shift = period === 1 ? until - from : 0n;
  return { from_ns: String(start - shift), until_ns: String(end - shift) };
}

export function barDrillDown(context: ChartDrillDown, row: QueryRow, groupLabel: string) {
  const { project, link, query, result } = context;
  const destination = liveDrillDown(project, link, query, row, result.group_by, result.window);
  return destination ? { ...destination, label: `${destination.label} · ${groupLabel}` } : undefined;
}

export function seriesDrillDown(context: ChartDrillDown, row: QueryRow, bucketStart: bigint) {
  if (row.is_other) return undefined;
  const { project, link, query, result } = context;
  const groupRow = Object.fromEntries(result.group_by.map((_, index) => [`d${index}`, row[`g${index}`] ?? null]));
  const window = seriesWindow(result, bucketStart, row.period);
  const destination = liveDrillDown(project, link, query, groupRow, result.group_by, window);
  if (!destination) return undefined;
  const time = formatInstant(window ? BigInt(window.from_ns) : bucketStart);
  return { ...destination, time };
}
