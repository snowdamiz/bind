import type { PreparedAnnotations } from "./annotations.ts";
import type { DrillDownContext, ItemLink } from "./drill-down.ts";

export const DISPLAY_PRIMITIVES = [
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
] as const;

export type DisplayPrimitive = (typeof DISPLAY_PRIMITIVES)[number];

export const QUERY_KINDS = [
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
] as const;

export type QueryKind = (typeof QUERY_KINDS)[number];

export const PRIMITIVE_LABELS: Readonly<Record<DisplayPrimitive, string>> = {
  metric_tile: "Metric tile",
  timeseries: "Time series",
  bar: "Bar chart",
  funnel: "Funnel",
  retention: "Retention",
  distribution: "Distribution",
  heatmap: "Heatmap",
  table: "Table",
  log_stream: "Log stream",
  entity_list: "Entity list",
  entity_timeline: "Entity timeline",
  alert_list: "Alert list",
  note: "Note",
};

export const PRIMITIVE_QUERY_KINDS: Readonly<Record<DisplayPrimitive, readonly QueryKind[]>> = {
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
  note: ["scalar"],
};

export type OwnershipOrigin = "agent" | "user" | "system";
export type ProvenanceCreator = "dashboard-agent" | "chat" | "user" | "system";
export type FreshnessCacheState = "fresh" | "cached" | "stale" | "live";

export type InspectOwnership = {
  readonly origin: OwnershipOrigin;
  readonly pinned: boolean;
  readonly user_modified: readonly string[];
};

export type InspectProvenance = {
  readonly created_by: ProvenanceCreator;
  readonly run?: string | undefined;
  readonly thread?: string | undefined;
  readonly reason?: string | undefined;
  readonly archetype?: string | undefined;
};

export type InspectFreshness = {
  /** RFC 3339 UTC timestamp when the data was last fetched. */
  readonly fetchedAt?: string | undefined;
  readonly cacheState?: FreshnessCacheState | undefined;
  readonly durationMs?: number | undefined;
  readonly rowCount?: number | undefined;
  readonly staleReason?: string | undefined;
};

export type NoteBindingQuery = {
  readonly query: Readonly<Record<string, unknown>>;
  readonly measure?: string | undefined;
  readonly format?: string | undefined;
};

export type InspectQuerySource =
  | {
      readonly kind: "ir";
      readonly ir: Readonly<Record<string, unknown>>;
      readonly logicalSql?: string | undefined;
    }
  | {
      readonly kind: "logical_sql";
      readonly sql: string;
    }
  | {
      readonly kind: "bindings";
      readonly bindings: Readonly<Record<string, NoteBindingQuery>>;
    }
  | {
      readonly kind: "alert_rules";
      readonly rules: readonly string[];
      readonly states: readonly string[];
    };

export type InspectSampleColumn = {
  readonly key: string;
  readonly label?: string | undefined;
};

export type InspectSampleRow = Readonly<Record<string, unknown>>;

export type InspectItem = {
  readonly id: string;
  readonly title: string;
  readonly description?: string | undefined;
  readonly primitive: DisplayPrimitive;
  readonly query: InspectQuerySource;
  readonly compiledSql: string;
  readonly sampleRows: readonly InspectSampleRow[];
  readonly sampleColumns?: readonly InspectSampleColumn[] | undefined;
  readonly ownership: InspectOwnership;
  readonly provenance?: InspectProvenance | undefined;
  readonly freshness: InspectFreshness;
  readonly link?: ItemLink | undefined;
  readonly drillDownContext?: DrillDownContext | undefined;
  readonly annotations?: PreparedAnnotations | undefined;
};

export const MAX_SAMPLE_ROWS = 10;
