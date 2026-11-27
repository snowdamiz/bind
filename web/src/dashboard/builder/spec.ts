import type { NumberFormat } from "../charts/format.ts";
import type {
  BuiltinGroupByDimension,
  DisplayPrimitive,
  EventGroupByDimension,
  EventTypeId,
  FieldId,
  FilterBarSpec,
  ItemId,
  PercentileName,
  QueryIr,
  QueryKind,
  RelativeDuration,
  RetentionPeriod,
  ScalarQuery,
  SortDirection,
} from "../controls/index.ts";
import type {
  AnnotationSource,
  EntityRef,
  ItemLink,
  OwnershipOrigin,
  ProvenanceCreator,
} from "../inspect/index.ts";

export const SPEC_VERSION = 1 as const;
export const GRID_COLUMNS = 12 as const;
export const MIN_LAYOUT_W = 1 as const;
export const MAX_LAYOUT_W = 12 as const;
export const MIN_LAYOUT_H = 1 as const;
export const MAX_LAYOUT_H = 24 as const;

export type PageId = `pg_${string}`;
export type SectionId = `sec_${string}`;
export type AlertRuleId = `alr_${string}`;

export const PAGE_ID_RE = /^pg_[0-9A-Za-z]{4,64}$/;
export const SECTION_ID_RE = /^sec_[0-9A-Za-z_]{1,64}$/;
export const ALERT_RULE_ID_RE = /^alr_[0-9A-Za-z]{4,64}$/;
export const ENTITY_ID_RE = /^ent_[0-9A-Za-z]{4,64}$/;
export const MEASURE_NAME_RE = /^[a-z][a-z0-9_]{0,63}$/;
export const USER_MODIFIED_PATH_RE = /^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$/;

export const PAGE_ICONS = [
  "activity",
  "bar-chart",
  "currency",
  "users",
  "alert",
  "logs",
  "layers",
  "grid",
] as const;

export type PageIcon = (typeof PAGE_ICONS)[number];

export const PAGE_ICON_LABELS: Readonly<Record<PageIcon, string>> = {
  activity: "Activity",
  "bar-chart": "Bar chart",
  currency: "Revenue",
  users: "Users",
  alert: "Alerts",
  logs: "Logs",
  layers: "Layers",
  grid: "Overview",
};

export type ScaleType = "linear" | "log";
export type GoodDirection = "up" | "down" | "neutral";
export type TimeseriesStyleConfig = "line" | "area" | "bar";
export type BarOrientation = "horizontal" | "vertical";
export type AlertIncidentStateConfig = "open" | "pending" | "firing" | "acknowledged" | "resolved";
export type LogStreamColumnConfig = "ts" | "severity" | "service" | "env" | "release" | "event" | "body";

export type TableColumnSpec = {
  readonly key: string;
  readonly label?: string;
  readonly format?: NumberFormat;
};

export type TableSortSpec = {
  readonly column: string;
  readonly direction: SortDirection;
};

export type MetricTileSpecConfig = {
  readonly format?: NumberFormat;
  readonly compare?: "none" | "previous_period";
  readonly good_direction?: GoodDirection;
  readonly sparkline?: boolean;
};

export type TimeseriesSpecConfig = {
  readonly style?: TimeseriesStyleConfig;
  readonly stack?: boolean;
  readonly y_format?: NumberFormat;
  readonly annotations?: readonly AnnotationSource[];
};

export type BarSpecConfig = {
  readonly orientation?: BarOrientation;
  readonly limit?: number;
  readonly other_bucket?: boolean;
  readonly format?: NumberFormat;
  readonly show_share?: boolean;
};

export type FunnelSpecConfig = {
  readonly window?: RelativeDuration;
  readonly breakdown?: EventGroupByDimension;
};

export type RetentionSpecConfig = {
  readonly period?: RetentionPeriod;
  readonly periods_shown?: number;
};

export type DistributionSpecConfig = {
  readonly buckets?: number;
  readonly percentiles?: readonly PercentileName[];
  readonly scale?: ScaleType;
  readonly format?: NumberFormat;
};

export type HeatmapSpecConfig = {
  readonly x: EventGroupByDimension;
  readonly y: EventGroupByDimension;
  readonly scale?: ScaleType;
  readonly format?: NumberFormat;
};

export type TableSpecConfig = {
  readonly columns: readonly TableColumnSpec[];
  readonly sort?: TableSortSpec;
  readonly row_link?: ItemLink;
};

export type LogStreamSpecConfig = {
  readonly columns?: readonly LogStreamColumnConfig[];
  readonly live?: boolean;
  readonly wrap?: boolean;
};

export type EntityListSpecConfig = {
  readonly entity: EntityRef;
  readonly columns: readonly TableColumnSpec[];
  readonly row_link?: ItemLink;
};

export type EntityTimelineSpecConfig = {
  readonly entity: EntityRef;
  readonly event_types?: readonly EventTypeId[];
};

export type AlertListSpecConfig = {
  readonly rules?: readonly AlertRuleId[];
  readonly states?: readonly AlertIncidentStateConfig[];
};

export type NoteBindingSpec = {
  readonly query: ScalarQuery;
  readonly measure?: string;
  readonly format?: NumberFormat;
};

export type NoteSpecConfig = {
  readonly text: string;
  readonly bindings?: Readonly<Record<string, NoteBindingSpec>>;
};

export type ItemConfigByPrimitive = {
  metric_tile: MetricTileSpecConfig;
  timeseries: TimeseriesSpecConfig;
  bar: BarSpecConfig;
  funnel: FunnelSpecConfig;
  retention: RetentionSpecConfig;
  distribution: DistributionSpecConfig;
  heatmap: HeatmapSpecConfig;
  table: TableSpecConfig;
  log_stream: LogStreamSpecConfig;
  entity_list: EntityListSpecConfig;
  entity_timeline: EntityTimelineSpecConfig;
  alert_list: AlertListSpecConfig;
  note: NoteSpecConfig;
};

/**
 * Persisted layout is strictly 12-column grid dimensions (`w` and `h`).
 * Pixel coordinates or grid `(x, y)` positions are never persisted.
 */
export type ItemLayout = {
  readonly w: number;
  readonly h: number;
};

export type OwnershipSpec = {
  readonly origin: OwnershipOrigin;
  readonly pinned: boolean;
  readonly user_modified: readonly string[];
};

export type ProvenanceSpec = {
  readonly created_by: ProvenanceCreator;
  readonly run?: string;
  readonly thread?: string;
  readonly reason?: string;
  readonly archetype?: string;
};

type ItemSpecBase<P extends DisplayPrimitive> = {
  readonly spec_version?: 1;
  readonly id: ItemId;
  readonly primitive: P;
  readonly title: string;
  readonly description?: string;
  readonly config: ItemConfigByPrimitive[P];
  readonly link?: ItemLink;
  readonly layout: ItemLayout;
  readonly ownership: OwnershipSpec;
  readonly provenance?: ProvenanceSpec;
};

export type QueryBackedItemFullSpec<
  P extends Exclude<DisplayPrimitive, "alert_list" | "note"> = Exclude<DisplayPrimitive, "alert_list" | "note">,
> = ItemSpecBase<P> & {
  readonly query: QueryIr;
};

export type StaticItemFullSpec<P extends "alert_list" | "note" = "alert_list" | "note"> = ItemSpecBase<P> & {
  readonly query?: undefined;
};

export type ItemSpec =
  | (ItemSpecBase<"metric_tile"> & { readonly query: Extract<QueryIr, { kind: "scalar" | "series" }> })
  | (ItemSpecBase<"timeseries"> & { readonly query: Extract<QueryIr, { kind: "series" }> })
  | (ItemSpecBase<"bar"> & { readonly query: Extract<QueryIr, { kind: "breakdown" }> })
  | (ItemSpecBase<"funnel"> & { readonly query: Extract<QueryIr, { kind: "funnel" }> })
  | (ItemSpecBase<"retention"> & { readonly query: Extract<QueryIr, { kind: "retention" }> })
  | (ItemSpecBase<"distribution"> & { readonly query: Extract<QueryIr, { kind: "distribution" }> })
  | (ItemSpecBase<"heatmap"> & { readonly query: Extract<QueryIr, { kind: "breakdown" }> })
  | (ItemSpecBase<"table"> & { readonly query: Extract<QueryIr, { kind: "breakdown" | "rows" }> })
  | (ItemSpecBase<"log_stream"> & { readonly query: Extract<QueryIr, { kind: "logs" }> })
  | (ItemSpecBase<"entity_list"> & { readonly query: Extract<QueryIr, { kind: "entities" }> })
  | (ItemSpecBase<"entity_timeline"> & { readonly query: Extract<QueryIr, { kind: "entity_timeline" }> })
  | StaticItemFullSpec<"alert_list">
  | StaticItemFullSpec<"note">;

export type SectionSpec = {
  readonly id: SectionId;
  readonly title: string;
  readonly items: readonly ItemId[];
};

export type PageSpec = {
  readonly id: PageId;
  readonly title: string;
  readonly icon?: PageIcon;
  readonly order: number;
  readonly filter_bar: FilterBarSpec;
  readonly sections: readonly SectionSpec[];
  readonly ownership: OwnershipSpec;
};

export type DashboardSnapshot = {
  readonly spec_version: 1;
  readonly pages: readonly PageSpec[];
  readonly items: readonly ItemSpec[];
};

export type CatalogFieldType = "string" | "number" | "boolean" | "timestamp" | "money" | "json";

export type CatalogField = {
  readonly id: FieldId;
  readonly name: string;
  readonly label: string;
  readonly type: CatalogFieldType;
  readonly retired?: boolean;
  readonly sampleValues?: readonly (string | number | boolean)[];
};

export type CatalogEventType = {
  readonly id: EventTypeId;
  readonly name: string;
  readonly label: string;
  readonly retired?: boolean;
  readonly fields: readonly CatalogField[];
};

export type CatalogEntity = {
  readonly ref: EntityRef;
  readonly label: string;
  readonly retired?: boolean;
};

export type CatalogAlertRule = {
  readonly id: AlertRuleId;
  readonly name: string;
  readonly retired?: boolean;
};

export type BuilderRegistryCatalog = {
  readonly events: readonly CatalogEventType[];
  readonly entities: readonly CatalogEntity[];
  readonly alertRules: readonly CatalogAlertRule[];
  readonly scopeSuggestions?: {
    readonly env?: readonly string[];
    readonly service?: readonly string[];
    readonly release?: readonly string[];
  };
};

export const ALLOWED_QUERY_KINDS_BY_PRIMITIVE: Readonly<Record<DisplayPrimitive, readonly QueryKind[]>> = {
  metric_tile: ["scalar", "series"],
  timeseries: ["series"],
  bar: ["breakdown"],
  funnel: ["funnel"],
  retention: ["retention"],
  distribution: ["distribution"],
  heatmap: ["breakdown"],
  table: ["breakdown", "rows"],
  log_stream: ["logs"],
  entity_list: ["entities"],
  entity_timeline: ["entity_timeline"],
  alert_list: [],
  note: [],
};

export const NUMERIC_AGGREGATIONS = new Set([
  "sum",
  "avg",
  "min",
  "max",
  "p50",
  "p90",
  "p95",
  "p99",
]);

export const BUILTIN_GROUP_BY_LABELS: Readonly<Record<BuiltinGroupByDimension, string>> = {
  event: "Event type",
  template: "Template",
  env: "Environment",
  service: "Service",
  release: "Release",
  severity: "Severity",
};

const ID_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

function randomIdSuffix(length: number): string {
  const bytes = new Uint8Array(length);
  if (typeof crypto !== "undefined" && typeof crypto.getRandomValues === "function") {
    crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < length; i++) {
      bytes[i] = Math.floor(Math.random() * 256);
    }
  }
  let out = "";
  for (let i = 0; i < length; i++) {
    out += ID_ALPHABET[bytes[i]! % ID_ALPHABET.length];
  }
  return out;
}

export function createPageId(existing?: ReadonlySet<string>): PageId {
  for (let i = 0; i < 64; i++) {
    const id = `pg_${randomIdSuffix(10)}` as PageId;
    if (!existing || !existing.has(id)) return id;
  }
  return `pg_${Date.now().toString(36).toUpperCase()}${randomIdSuffix(4)}` as PageId;
}

export function createSectionId(existing?: ReadonlySet<string>): SectionId {
  for (let i = 0; i < 64; i++) {
    const id = `sec_${randomIdSuffix(8)}` as SectionId;
    if (!existing || !existing.has(id)) return id;
  }
  return `sec_${Date.now().toString(36).toUpperCase()}${randomIdSuffix(4)}` as SectionId;
}

export function createItemId(existing?: ReadonlySet<string>): ItemId {
  for (let i = 0; i < 64; i++) {
    const id = `itm_${randomIdSuffix(10)}` as ItemId;
    if (!existing || !existing.has(id)) return id;
  }
  return `itm_${Date.now().toString(36).toUpperCase()}${randomIdSuffix(4)}` as ItemId;
}

export function clampLayout(layout: ItemLayout): ItemLayout {
  return {
    w: Math.max(MIN_LAYOUT_W, Math.min(MAX_LAYOUT_W, Math.round(layout.w))),
    h: Math.max(MIN_LAYOUT_H, Math.min(MAX_LAYOUT_H, Math.round(layout.h))),
  };
}

export function findCatalogField(
  catalog: BuilderRegistryCatalog,
  fieldId: FieldId,
): { readonly event: CatalogEventType; readonly field: CatalogField } | null {
  for (const event of catalog.events) {
    const field = event.fields.find((candidate) => candidate.id === fieldId);
    if (field) return { event, field };
  }
  return null;
}

export function isNumericFieldType(type: CatalogFieldType): boolean {
  return type === "number" || type === "money";
}
