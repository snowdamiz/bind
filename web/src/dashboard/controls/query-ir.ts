/**
 * Settled Query IR TypeScript contract derived from:
 * - lib/query/schema/schemas/query-common.schema.json
 * - lib/query/schema/schemas/query-ir.schema.json
 * - lib/query/schema/schemas/item-spec.schema.json
 */

export type EventTypeId = `evt_${string}`;
export type FieldId = `fld_${string}`;
export type EntityId = `ent_${string}`;
export type ItemId = `itm_${string}`;
export type MeasureName = string;
export type RelativeDuration = `${number}${"s" | "m" | "h" | "d" | "w"}`;
export type SeriesInterval = "auto" | RelativeDuration;
export type CompareMode = "previous_period";
export type SortDirection = "asc" | "desc";
export type RetentionPeriod = "hour" | "day" | "week" | "month";
export type PercentileName = "p25" | "p50" | "p75" | "p90" | "p95" | "p99";
export type EntityRole = "actor" | "account";
export type EntityRef = EntityRole | EntityId;

export const EVENT_TYPE_ID_RE = /^evt_[0-9A-Za-z]{4,64}$/;
export const FIELD_ID_RE = /^fld_[0-9A-Za-z]{4,64}$/;
export const ITEM_ID_RE = /^itm_[0-9A-Za-z]{4,64}$/;
export const RELATIVE_DURATION_RE = /^[1-9][0-9]*(?:s|m|h|d|w)$/;
export const RFC3339_INSTANT_RE =
  /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})$/;

export const SCOPE_FIELDS = ["env", "service", "release"] as const;
export type BuiltinTextFilterField = (typeof SCOPE_FIELDS)[number];

export const BUILTIN_FILTER_FIELDS = ["env", "service", "release", "severity"] as const;
export type BuiltinFilterField = (typeof BUILTIN_FILTER_FIELDS)[number];

export const BUILTIN_GROUP_BY_DIMENSIONS = [
  "event",
  "template",
  "env",
  "service",
  "release",
  "severity",
] as const;
export type BuiltinGroupByDimension = (typeof BUILTIN_GROUP_BY_DIMENSIONS)[number];
export type EventGroupByDimension = FieldId | BuiltinGroupByDimension;

export const FILTER_OPS = ["eq", "ne", "in", "gt", "gte", "lt", "lte", "contains", "exists"] as const;
export type FilterOp = (typeof FILTER_OPS)[number];

export const COMPARISON_OPS = ["eq", "ne", "gt", "gte", "lt", "lte"] as const;
export type ComparisonOp = (typeof COMPARISON_OPS)[number];

export const MAX_EVENT_FILTERS = 32;
export const MAX_LOG_FILTERS = 16;
export const MAX_EVENT_IN_VALUES = 64;
export const MAX_LOG_IN_VALUES = 16;
export const MAX_LOG_TEXT_LENGTH = 256;

export type TimeRangeSpec =
  | { readonly range: RelativeDuration }
  | { readonly from: string; readonly until: string }
  | { readonly from_ns: string; readonly until_ns: string };

export type TimeRangeWithCompareSpec =
  | { readonly range: RelativeDuration; readonly compare?: CompareMode }
  | { readonly from: string; readonly until: string; readonly compare?: CompareMode }
  | { readonly from_ns: string; readonly until_ns: string; readonly compare?: CompareMode };

export type SeriesTimeSpec =
  | { readonly range: RelativeDuration; readonly interval?: SeriesInterval; readonly compare?: CompareMode }
  | { readonly from: string; readonly until: string; readonly interval?: SeriesInterval; readonly compare?: CompareMode }
  | { readonly from_ns: string; readonly until_ns: string; readonly interval?: SeriesInterval; readonly compare?: CompareMode };

export type SingleEventSource = { readonly event: EventTypeId };
export type MultiEventSource = { readonly events: readonly EventTypeId[] };
export type EventSource = SingleEventSource | MultiEventSource;
export type ProjectSource = { readonly scope: "project" };
export type QuerySource = SingleEventSource | MultiEventSource | ProjectSource;

export type BuiltinTextFilter =
  | { readonly field: BuiltinTextFilterField; readonly op: ComparisonOp | "contains"; readonly value: string }
  | { readonly field: BuiltinTextFilterField; readonly op: "in"; readonly value: readonly string[] }
  | { readonly field: BuiltinTextFilterField; readonly op: "exists"; readonly value?: boolean | null };

export type SeverityFilter =
  | { readonly field: "severity"; readonly op: ComparisonOp; readonly value: number }
  | { readonly field: "severity"; readonly op: "in"; readonly value: readonly number[] }
  | { readonly field: "severity"; readonly op: "exists"; readonly value?: boolean | null };

export type FieldFilterPredicate =
  | { readonly field: FieldId; readonly op: "eq" | "ne"; readonly value: string | number | boolean }
  | { readonly field: FieldId; readonly op: "gt" | "gte" | "lt" | "lte"; readonly value: number | string }
  | { readonly field: FieldId; readonly op: "contains"; readonly value: string }
  | { readonly field: FieldId; readonly op: "in"; readonly value: readonly (string | number | boolean)[] }
  | { readonly field: FieldId; readonly op: "exists"; readonly value?: boolean | null };

export type ProjectFilter = BuiltinTextFilter | SeverityFilter;
export type EventFilter = BuiltinTextFilter | SeverityFilter | FieldFilterPredicate;

export type LogIrFilter =
  | { readonly field: BuiltinTextFilterField; readonly op: ComparisonOp | "contains"; readonly value: string }
  | { readonly field: BuiltinTextFilterField; readonly op: "in"; readonly value: readonly string[] }
  | { readonly field: BuiltinTextFilterField; readonly op: "exists"; readonly value?: true | null }
  | { readonly field: "severity"; readonly op: ComparisonOp; readonly value: number }
  | { readonly field: "severity"; readonly op: "in"; readonly value: readonly number[] }
  | { readonly field: "severity"; readonly op: "exists"; readonly value?: true | null };

export type QueryFilter = EventFilter | ProjectFilter | LogIrFilter;

export type Aggregation =
  | "count"
  | "count_distinct"
  | "sum"
  | "avg"
  | "min"
  | "max"
  | "p50"
  | "p90"
  | "p95"
  | "p99"
  | "rate";

export type FormulaMeasure = {
  readonly name: MeasureName;
  readonly formula: string;
};

export type EventAggregateMeasure = {
  readonly name: MeasureName;
  readonly agg: Aggregation;
  readonly field?: FieldId | EntityRole | BuiltinGroupByDimension;
  readonly where?: readonly EventFilter[];
};

export type ProjectAggregateMeasure = {
  readonly name: MeasureName;
  readonly agg: "count" | "count_distinct" | "rate";
  readonly field?: EntityRole | BuiltinGroupByDimension;
  readonly where?: readonly ProjectFilter[];
};

export type EventMeasure = EventAggregateMeasure | FormulaMeasure;
export type ProjectMeasure = ProjectAggregateMeasure | FormulaMeasure;

export type ScalarQuery =
  | {
      readonly kind: "scalar";
      readonly source: ProjectSource;
      readonly measures: readonly ProjectMeasure[];
      readonly filters?: readonly ProjectFilter[];
      readonly time?: TimeRangeWithCompareSpec;
    }
  | {
      readonly kind: "scalar";
      readonly source: EventSource;
      readonly measures: readonly EventMeasure[];
      readonly filters?: readonly EventFilter[];
      readonly time?: TimeRangeWithCompareSpec;
    };

export type SeriesQuery =
  | {
      readonly kind: "series";
      readonly source: ProjectSource;
      readonly measures: readonly ProjectMeasure[];
      readonly filters?: readonly ProjectFilter[];
      readonly group_by?: readonly BuiltinGroupByDimension[];
      readonly limit?: number;
      readonly time: SeriesTimeSpec;
    }
  | {
      readonly kind: "series";
      readonly source: EventSource;
      readonly measures: readonly EventMeasure[];
      readonly filters?: readonly EventFilter[];
      readonly group_by?: readonly EventGroupByDimension[];
      readonly limit?: number;
      readonly time: SeriesTimeSpec;
    };

export type BreakdownQuery =
  | {
      readonly kind: "breakdown";
      readonly source: ProjectSource;
      readonly measures: readonly ProjectMeasure[];
      readonly group_by: readonly BuiltinGroupByDimension[];
      readonly filters?: readonly ProjectFilter[];
      readonly limit?: number;
      readonly other_bucket?: boolean;
      readonly sort?: { readonly by: MeasureName | BuiltinGroupByDimension; readonly direction: SortDirection };
      readonly time?: TimeRangeWithCompareSpec;
    }
  | {
      readonly kind: "breakdown";
      readonly source: EventSource;
      readonly measures: readonly EventMeasure[];
      readonly group_by: readonly EventGroupByDimension[];
      readonly filters?: readonly EventFilter[];
      readonly limit?: number;
      readonly other_bucket?: boolean;
      readonly sort?: { readonly by: MeasureName | EventGroupByDimension; readonly direction: SortDirection };
      readonly time?: TimeRangeWithCompareSpec;
    };

export type FunnelStep = {
  readonly event: EventTypeId;
  readonly label?: string;
  readonly where?: readonly EventFilter[];
};

export type FunnelQuery = {
  readonly kind: "funnel";
  readonly source: EventSource;
  readonly entity?: EntityRef;
  readonly steps: readonly FunnelStep[];
  readonly window: RelativeDuration;
  readonly filters?: readonly EventFilter[];
  readonly group_by?: readonly EventGroupByDimension[];
  readonly time: TimeRangeWithCompareSpec;
};

export type RetentionQuery = {
  readonly kind: "retention";
  readonly source: EventSource;
  readonly entity?: EntityRef;
  readonly cohort: { readonly event: EventTypeId; readonly where?: readonly EventFilter[] };
  readonly return?: {
    readonly event?: EventTypeId;
    readonly events?: readonly EventTypeId[];
    readonly where?: readonly EventFilter[];
  };
  readonly period: RetentionPeriod;
  readonly periods: number;
  readonly filters?: readonly EventFilter[];
  readonly time: TimeRangeWithCompareSpec;
};

export type DistributionQuery = {
  readonly kind: "distribution";
  readonly source: EventSource;
  readonly field: FieldId;
  readonly buckets?: number;
  readonly percentiles?: readonly PercentileName[];
  readonly filters?: readonly EventFilter[];
  readonly time: TimeRangeWithCompareSpec;
};

export type RowColumn =
  | FieldId
  | "ts"
  | "event"
  | "env"
  | "service"
  | "release"
  | "severity"
  | "actor"
  | "account";

export type RowsQuery = {
  readonly kind: "rows";
  readonly source: EventSource;
  readonly fields: readonly RowColumn[];
  readonly filters?: readonly EventFilter[];
  readonly sort?: { readonly field: RowColumn; readonly direction: SortDirection };
  readonly limit?: number;
  readonly time: TimeRangeSpec;
};

export type LogsItemQuery = {
  readonly kind: "logs";
  readonly source?: ProjectSource;
  readonly filters?: readonly LogIrFilter[];
  readonly text?: string;
  readonly limit?: number;
  readonly time: TimeRangeSpec;
};

export type EntitiesQuery = {
  readonly kind: "entities";
  readonly source: EventSource;
  readonly entity: EntityRef;
  readonly measures: readonly EventMeasure[];
  readonly filters?: readonly EventFilter[];
  readonly sort?: { readonly by: MeasureName | "first_seen" | "last_seen"; readonly direction: SortDirection };
  readonly limit?: number;
  readonly time: TimeRangeWithCompareSpec;
};

export type EntityTimelineQuery =
  | {
      readonly kind: "entity_timeline";
      readonly source: ProjectSource;
      readonly entity: EntityRef;
      readonly entity_value?: string;
      readonly filters?: readonly ProjectFilter[];
      readonly limit?: number;
      readonly order?: SortDirection;
      readonly time: TimeRangeSpec;
    }
  | {
      readonly kind: "entity_timeline";
      readonly source: EventSource;
      readonly entity: EntityRef;
      readonly entity_value?: string;
      readonly filters?: readonly EventFilter[];
      readonly limit?: number;
      readonly order?: SortDirection;
      readonly time: TimeRangeSpec;
    };

export type QueryIr =
  | ScalarQuery
  | SeriesQuery
  | BreakdownQuery
  | FunnelQuery
  | RetentionQuery
  | DistributionQuery
  | RowsQuery
  | LogsItemQuery
  | EntitiesQuery
  | EntityTimelineQuery;

export type QueryKind = QueryIr["kind"];

export type DisplayPrimitive =
  | "metric_tile"
  | "timeseries"
  | "bar"
  | "funnel"
  | "retention"
  | "distribution"
  | "heatmap"
  | "table"
  | "log_stream"
  | "entity_list"
  | "entity_timeline"
  | "alert_list"
  | "note";

export type QueryBackedDisplayPrimitive = Exclude<DisplayPrimitive, "alert_list" | "note">;

export function isEventTypeId(value: string): value is EventTypeId {
  return EVENT_TYPE_ID_RE.test(value);
}

export function isFieldId(value: string): value is FieldId {
  return FIELD_ID_RE.test(value);
}

export function isItemId(value: string): value is ItemId {
  return ITEM_ID_RE.test(value);
}

export function isRelativeDuration(value: string): value is RelativeDuration {
  return RELATIVE_DURATION_RE.test(value);
}

export function isRfc3339Instant(value: string): boolean {
  if (!RFC3339_INSTANT_RE.test(value)) return false;
  return !Number.isNaN(Date.parse(value));
}

export function isBuiltinGroupByDimension(value: string): value is BuiltinGroupByDimension {
  return (BUILTIN_GROUP_BY_DIMENSIONS as readonly string[]).includes(value);
}

export function isProjectSource(source: QuerySource | undefined): source is ProjectSource {
  return source !== undefined && "scope" in source && source.scope === "project";
}

export function querySourceEventIds(query: QueryIr): readonly EventTypeId[] {
  if (query.kind === "logs" || isProjectSource(query.source)) return [];
  return "event" in query.source ? [query.source.event] : query.source.events;
}

export function queryAcceptsFieldFilters(query: QueryIr): boolean {
  return query.kind !== "logs" && !isProjectSource(query.source);
}

export function querySupportsCompare(query: QueryIr): boolean {
  switch (query.kind) {
    case "scalar":
    case "series":
    case "breakdown":
    case "funnel":
    case "retention":
    case "distribution":
    case "entities":
      return true;
    case "rows":
    case "logs":
    case "entity_timeline":
      return false;
  }
}

export function querySupportsGroupBy(query: QueryIr): query is SeriesQuery | BreakdownQuery | FunnelQuery {
  return query.kind === "series" || query.kind === "breakdown" || query.kind === "funnel";
}

/**
 * Deterministic canonical JSON serialization with sorted object keys and omitted undefined fields.
 * Used to key effective item requests so identical effective queries produce identical keys.
 */
export function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) {
    return `[${value.map((item) => canonicalJson(item)).join(",")}]`;
  }
  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${canonicalJson(v)}`).join(",")}}`;
}

export function queryRequestKey(query: QueryIr): string {
  return canonicalJson(query);
}
