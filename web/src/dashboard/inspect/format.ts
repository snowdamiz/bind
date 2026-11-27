import { ago } from "../../lib/when.ts";
import { ANNOTATION_SOURCES, type AnnotationSource, type PreparedAnnotations } from "./annotations.ts";
import {
  MAX_SAMPLE_ROWS,
  type FreshnessCacheState,
  type InspectFreshness,
  type InspectQuerySource,
  type InspectSampleColumn,
  type InspectSampleRow,
  type OwnershipOrigin,
  type ProvenanceCreator,
} from "./types.ts";

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"] as const;
const pad2 = (value: number): string => String(value).padStart(2, "0");

export function formatUtcTimestamp(input: string | number): string {
  const ms = typeof input === "number" ? input : Date.parse(input);
  if (!Number.isFinite(ms)) return String(input);
  const date = new Date(ms);
  const month = MONTHS[date.getUTCMonth()] ?? "Jan";
  return `${month} ${date.getUTCDate()}, ${date.getUTCFullYear()} ${pad2(date.getUTCHours())}:${pad2(date.getUTCMinutes())}:${pad2(date.getUTCSeconds())} UTC`;
}

export function formatRelativeFreshness(fetchedAt: string, now: Date = new Date()): string {
  const ms = Date.parse(fetchedAt);
  if (!Number.isFinite(ms)) return "Unknown";
  return ago(new Date(ms), now);
}

export function cacheStateLabel(state: FreshnessCacheState | undefined): string {
  switch (state) {
    case "fresh":
      return "Fresh";
    case "cached":
      return "Cached";
    case "stale":
      return "Stale";
    case "live":
      return "Live";
    default:
      return "Fetched";
  }
}

export function formatDurationMs(durationMs: number | undefined): string | null {
  if (durationMs === undefined || !Number.isFinite(durationMs) || durationMs < 0) return null;
  if (durationMs >= 1000) return `${(durationMs / 1000).toFixed(2)} s`;
  return `${Math.round(durationMs)} ms`;
}

export function formatRowSummary(freshness: InspectFreshness, sampledCount: number): string {
  if (freshness.rowCount !== undefined && Number.isFinite(freshness.rowCount)) {
    const total = new Intl.NumberFormat("en-US").format(freshness.rowCount);
    return `${sampledCount} sampled of ${total} ${freshness.rowCount === 1 ? "row" : "rows"}`;
  }
  return `${sampledCount} sample ${sampledCount === 1 ? "row" : "rows"}`;
}

export function formatOriginLabel(origin: OwnershipOrigin): string {
  switch (origin) {
    case "agent":
      return "Agent";
    case "user":
      return "User";
    case "system":
      return "System";
  }
}

export function formatCreatorLabel(creator: ProvenanceCreator): string {
  switch (creator) {
    case "dashboard-agent":
      return "Dashboard agent";
    case "chat":
      return "Chat";
    case "user":
      return "User";
    case "system":
      return "System";
  }
}

export type FormattedQueryBlock = {
  readonly label: string;
  readonly code: string;
  readonly logicalSql?: string | undefined;
};

export function formatQuerySource(source: InspectQuerySource): FormattedQueryBlock {
  switch (source.kind) {
    case "ir":
      return {
        label: "Query IR",
        code: JSON.stringify(source.ir, null, 2),
        logicalSql: source.logicalSql,
      };
    case "logical_sql":
      return {
        label: "Logical SQL",
        code: source.sql,
      };
    case "bindings":
      return {
        label: "Query IR (scalar bindings)",
        code: JSON.stringify(source.bindings, null, 2),
      };
    case "alert_rules":
      return {
        label: "Alert rule filter",
        code: JSON.stringify({ rules: source.rules, states: source.states }, null, 2),
      };
  }
}

export type NormalizedSampleTable = {
  readonly columns: readonly { readonly key: string; readonly label: string }[];
  readonly rows: readonly InspectSampleRow[];
  readonly totalProvided: number;
  readonly truncated: boolean;
};

export function normalizeSampleRows(
  rows: readonly InspectSampleRow[],
  columns?: readonly InspectSampleColumn[],
  maxRows: number = MAX_SAMPLE_ROWS,
): NormalizedSampleTable {
  const limit = Math.max(0, Math.floor(maxRows));
  const bounded = rows.slice(0, limit);

  if (columns && columns.length > 0) {
    return {
      columns: columns.map((col) => ({ key: col.key, label: col.label ?? col.key })),
      rows: bounded,
      totalProvided: rows.length,
      truncated: rows.length > bounded.length,
    };
  }

  const seen = new Set<string>();
  const inferred: { key: string; label: string }[] = [];
  for (const row of bounded) {
    for (const key of Object.keys(row)) {
      if (!seen.has(key)) {
        seen.add(key);
        inferred.push({ key, label: key });
      }
    }
  }

  return {
    columns: inferred,
    rows: bounded,
    totalProvided: rows.length,
    truncated: rows.length > bounded.length,
  };
}

export function formatCellValue(value: unknown): string {
  if (value === null || value === undefined) return "—";
  if (typeof value === "number") {
    return Number.isFinite(value) ? new Intl.NumberFormat("en-US", { maximumFractionDigits: 4 }).format(value) : "—";
  }
  if (typeof value === "boolean") return value ? "true" : "false";
  if (typeof value === "string") return value === "" ? "—" : value;
  try {
    return JSON.stringify(value);
  } catch {
    return String(value);
  }
}

const COLLAPSED_NOUNS: Readonly<Record<AnnotationSource, readonly [string, string]>> = {
  deploys: ["deploy", "deploys"],
  alerts: ["alert", "alerts"],
  parser_changes: ["parser change", "parser changes"],
};

export function formatCollapsedSummary(prepared: PreparedAnnotations): string | null {
  if (prepared.collapsedCount <= 0) return null;
  const parts: string[] = [];
  for (const source of ANNOTATION_SOURCES) {
    const count = prepared.collapsedByKind[source];
    if (count > 0) {
      const [singular, plural] = COLLAPSED_NOUNS[source];
      parts.push(`${count} ${count === 1 ? singular : plural}`);
    }
  }
  const detail = parts.length > 0 ? ` (${parts.join(", ")})` : "";
  return `+${prepared.collapsedCount} more ${prepared.collapsedCount === 1 ? "annotation" : "annotations"} collapsed${detail}`;
}
