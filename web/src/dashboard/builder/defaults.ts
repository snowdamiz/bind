import type {
  BreakdownQuery,
  DisplayPrimitive,
  EntityTimelineQuery,
  EventGroupByDimension,
  EventTypeId,
  FieldId,
  FilterBarSpec,
  ItemId,
  QueryKind,
  ScalarQuery,
  SeriesQuery,
} from "../controls/index.ts";
import { PRIMITIVE_LABELS } from "../inspect/index.ts";
import {
  SPEC_VERSION,
  createItemId,
  createPageId,
  createSectionId,
  isNumericFieldType,
  type BuilderRegistryCatalog,
  type CatalogEventType,
  type CatalogField,
  type ItemLayout,
  type ItemSpec,
  type PageIcon,
  type PageSpec,
  type SectionSpec,
} from "./spec.ts";

export const DEFAULT_LAYOUT_BY_PRIMITIVE: Readonly<Record<DisplayPrimitive, ItemLayout>> = {
  metric_tile: { w: 4, h: 2 },
  timeseries: { w: 8, h: 4 },
  bar: { w: 6, h: 4 },
  funnel: { w: 6, h: 4 },
  retention: { w: 8, h: 4 },
  distribution: { w: 6, h: 4 },
  heatmap: { w: 6, h: 4 },
  table: { w: 12, h: 4 },
  log_stream: { w: 12, h: 4 },
  entity_list: { w: 6, h: 4 },
  entity_timeline: { w: 6, h: 4 },
  alert_list: { w: 6, h: 3 },
  note: { w: 6, h: 2 },
};

export function activeCatalogEvents(catalog: BuilderRegistryCatalog): readonly CatalogEventType[] {
  return catalog.events.filter((event) => !event.retired);
}

export function activeFieldsForEvent(event: CatalogEventType | undefined): readonly CatalogField[] {
  if (!event) return [];
  return event.fields.filter((field) => !field.retired);
}

function firstEvent(catalog: BuilderRegistryCatalog): CatalogEventType | undefined {
  return activeCatalogEvents(catalog)[0];
}

function secondEvent(catalog: BuilderRegistryCatalog): CatalogEventType | undefined {
  const active = activeCatalogEvents(catalog);
  return active[1] ?? active[0];
}

function firstNumericField(event: CatalogEventType | undefined): CatalogField | undefined {
  return activeFieldsForEvent(event).find((f) => isNumericFieldType(f.type));
}

function firstStringField(event: CatalogEventType | undefined): CatalogField | undefined {
  return activeFieldsForEvent(event).find((f) => f.type === "string");
}

function defaultEntity(catalog: BuilderRegistryCatalog) {
  return catalog.entities.find((e) => !e.retired)?.ref ?? "actor";
}

function defaultAlertRuleIds(catalog: BuilderRegistryCatalog) {
  return catalog.alertRules.filter((r) => !r.retired).slice(0, 2).map((r) => r.id);
}

export function createDefaultFilterBar(catalog: BuilderRegistryCatalog): FilterBarSpec {
  const defaultEnv = catalog.scopeSuggestions?.env?.[0];
  const controls: FilterBarSpec["controls"][number][] = [
    { primitive: "time_range", default: "24h", allow_compare: true },
    defaultEnv
      ? { primitive: "scope_filter", default: { env: defaultEnv } }
      : { primitive: "scope_filter" },
  ];
  return { controls };
}

export function createDefaultSection(
  title = "Overview",
  existingIds?: ReadonlySet<string>,
): SectionSpec {
  return {
    id: createSectionId(existingIds),
    title,
    items: [],
  };
}

export function createDefaultPage(
  catalog: BuilderRegistryCatalog,
  options: {
    readonly title: string;
    readonly icon?: PageIcon | undefined;
    readonly order: number;
    readonly filter_bar?: FilterBarSpec | undefined;
    readonly pinned?: boolean | undefined;
    readonly existingPageIds?: ReadonlySet<string> | undefined;
    readonly existingSectionIds?: ReadonlySet<string> | undefined;
    readonly initialSectionTitle?: string | undefined;
  },
): PageSpec {
  return {
    id: createPageId(options.existingPageIds),
    title: options.title.trim(),
    ...(options.icon ? { icon: options.icon } : {}),
    order: options.order,
    filter_bar: options.filter_bar ?? createDefaultFilterBar(catalog),
    sections: [createDefaultSection(options.initialSectionTitle ?? "Overview", options.existingSectionIds)],
    ownership: {
      origin: "user",
      pinned: options.pinned ?? false,
      user_modified: [],
    },
  };
}

export function buildDefaultItemForPrimitive(
  primitive: DisplayPrimitive,
  catalog: BuilderRegistryCatalog,
  options?: {
    readonly id?: ItemId | undefined;
    readonly title?: string | undefined;
    readonly description?: string | undefined;
    readonly queryKind?: QueryKind | undefined;
    readonly layout?: ItemLayout | undefined;
    readonly pinned?: boolean | undefined;
    readonly existingItemIds?: ReadonlySet<string> | undefined;
  },
): ItemSpec {
  const id = options?.id ?? createItemId(options?.existingItemIds);
  const title = options?.title?.trim() || PRIMITIVE_LABELS[primitive];
  const layout = options?.layout ?? DEFAULT_LAYOUT_BY_PRIMITIVE[primitive];
  const ownership = {
    origin: "user" as const,
    pinned: options?.pinned ?? false,
    user_modified: [] as readonly string[],
  };
  const provenance = { created_by: "user" as const };
  const base = {
    spec_version: SPEC_VERSION,
    id,
    title,
    ...(options?.description ? { description: options.description } : {}),
    layout,
    ownership,
    provenance,
  };

  const ev1 = firstEvent(catalog);
  const ev2 = secondEvent(catalog);
  const numField = firstNumericField(ev1);
  const strField = firstStringField(ev1);
  const fallbackEventId = (ev1?.id ?? "evt_01DEFAULT01") as EventTypeId;
  const fallbackEvent2Id = (ev2?.id ?? fallbackEventId) as EventTypeId;
  const fallbackNumFieldId = (numField?.id ?? "fld_01NUMVAL01") as FieldId;
  const groupDim: EventGroupByDimension = strField?.id ?? "service";
  const entity = defaultEntity(catalog);

  switch (primitive) {
    case "metric_tile": {
      const kind = options?.queryKind === "series" ? "series" : "scalar";
      const query: ScalarQuery | SeriesQuery = ev1
        ? kind === "series"
          ? {
              kind: "series",
              source: { event: ev1.id },
              measures: [
                numField
                  ? { name: numField.name, agg: "sum", field: numField.id }
                  : { name: "total", agg: "count" },
              ],
              time: { range: "24h", interval: "auto", compare: "previous_period" },
            }
          : {
              kind: "scalar",
              source: { event: ev1.id },
              measures: [
                numField
                  ? { name: numField.name, agg: "sum", field: numField.id }
                  : { name: "total", agg: "count" },
              ],
              time: { range: "24h", compare: "previous_period" },
            }
        : kind === "series"
          ? {
              kind: "series",
              source: { scope: "project" },
              measures: [{ name: "total", agg: "count" }],
              time: { range: "24h", interval: "auto", compare: "previous_period" },
            }
          : {
              kind: "scalar",
              source: { scope: "project" },
              measures: [{ name: "total", agg: "count" }],
              time: { range: "24h", compare: "previous_period" },
            };
      return {
        ...base,
        primitive: "metric_tile",
        query,
        config: {
          format: numField?.type === "money" ? "currency_usd" : "number",
          compare: "previous_period",
          good_direction: "up",
          sparkline: kind === "series",
        },
      };
    }
    case "timeseries": {
      const query: SeriesQuery = ev1
        ? {
            kind: "series",
            source: { event: ev1.id },
            measures: [
              numField
                ? { name: numField.name, agg: "sum", field: numField.id }
                : { name: "events", agg: "count" },
            ],
            group_by: [],
            time: { range: "24h", interval: "auto" },
          }
        : {
            kind: "series",
            source: { scope: "project" },
            measures: [{ name: "events", agg: "count" }],
            group_by: [],
            time: { range: "24h", interval: "auto" },
          };
      return {
        ...base,
        primitive: "timeseries",
        query,
        config: {
          style: "area",
          stack: false,
          y_format: numField?.type === "money" ? "currency_usd" : "number",
          annotations: ["deploys"],
        },
      };
    }
    case "bar": {
      const query: BreakdownQuery = ev1
        ? {
            kind: "breakdown",
            source: { event: ev1.id },
            measures: [
              numField
                ? { name: numField.name, agg: "sum", field: numField.id }
                : { name: "total", agg: "count" },
            ],
            group_by: [groupDim],
            limit: 8,
            other_bucket: true,
            time: { range: "24h" },
          }
        : {
            kind: "breakdown",
            source: { scope: "project" },
            measures: [{ name: "total", agg: "count" }],
            group_by: ["service"],
            limit: 8,
            other_bucket: true,
            time: { range: "24h" },
          };
      return {
        ...base,
        primitive: "bar",
        query,
        config: {
          orientation: "horizontal",
          limit: 8,
          other_bucket: true,
          format: numField?.type === "money" ? "currency_usd" : "number",
          show_share: false,
        },
      };
    }
    case "funnel": {
      const steps =
        ev1 && ev2 && ev1.id !== ev2.id
          ? [
              { event: ev1.id, label: ev1.label },
              { event: ev2.id, label: ev2.label },
            ]
          : [
              { event: fallbackEventId, label: ev1?.label ?? "Step 1" },
              { event: fallbackEvent2Id, label: "Step 2" },
            ];
      const eventIds = Array.from(new Set(steps.map((s) => s.event)));
      return {
        ...base,
        primitive: "funnel",
        query: {
          kind: "funnel",
          source: eventIds.length === 1 ? { event: eventIds[0]! } : { events: eventIds },
          entity,
          steps,
          window: "1h",
          time: { range: "7d" },
        },
        config: {
          window: "1h",
        },
      };
    }
    case "retention": {
      return {
        ...base,
        primitive: "retention",
        query: {
          kind: "retention",
          source: { event: fallbackEventId },
          entity,
          cohort: { event: fallbackEventId },
          return: { event: fallbackEventId },
          period: "day",
          periods: 7,
          time: { range: "30d" },
        },
        config: {
          period: "day",
          periods_shown: 7,
        },
      };
    }
    case "distribution": {
      return {
        ...base,
        primitive: "distribution",
        query: {
          kind: "distribution",
          source: { event: fallbackEventId },
          field: fallbackNumFieldId,
          buckets: 12,
          percentiles: ["p50", "p90", "p95", "p99"],
          time: { range: "24h" },
        },
        config: {
          buckets: 12,
          percentiles: ["p50", "p90", "p95", "p99"],
          scale: "linear",
          format: numField?.type === "money" ? "currency_usd" : "number",
        },
      };
    }
    case "heatmap": {
      const query: BreakdownQuery = ev1
        ? {
            kind: "breakdown",
            source: { event: ev1.id },
            measures: [{ name: "total", agg: "count" }],
            group_by: [groupDim, "env"],
            time: { range: "24h" },
          }
        : {
            kind: "breakdown",
            source: { scope: "project" },
            measures: [{ name: "total", agg: "count" }],
            group_by: ["service", "env"],
            time: { range: "24h" },
          };
      return {
        ...base,
        primitive: "heatmap",
        query,
        config: {
          x: ev1 ? groupDim : "service",
          y: "env",
          scale: "linear",
          format: "number",
        },
      };
    }
    case "table": {
      const kind = options?.queryKind === "rows" && ev1 ? "rows" : "breakdown";
      if (kind === "rows" && ev1) {
        const cols = activeFieldsForEvent(ev1).slice(0, 2);
        return {
          ...base,
          primitive: "table",
          query: {
            kind: "rows",
            source: { event: ev1.id },
            fields: ["ts", "service", ...cols.map((f) => f.id)],
            limit: 25,
            time: { range: "24h" },
          },
          config: {
            columns: [
              { key: "ts", label: "Time" },
              { key: "service", label: "Service" },
              ...cols.map((f) => ({
                key: f.id,
                label: f.label,
                ...(f.type === "money" ? { format: "currency_usd" as const } : {}),
              })),
            ],
          },
        };
      }
      const query: BreakdownQuery = ev1
        ? {
            kind: "breakdown",
            source: { event: ev1.id },
            measures: [{ name: "total", agg: "count" }],
            group_by: [groupDim],
            limit: 15,
            time: { range: "24h" },
          }
        : {
            kind: "breakdown",
            source: { scope: "project" },
            measures: [{ name: "total", agg: "count" }],
            group_by: ["service"],
            limit: 15,
            time: { range: "24h" },
          };
      const dim = ev1 ? groupDim : "service";
      return {
        ...base,
        primitive: "table",
        query,
        config: {
          columns: [
            { key: dim, label: strField?.label ?? "Service" },
            { key: "total", label: "Count", format: "number" },
          ],
          sort: { column: "total", direction: "desc" },
        },
      };
    }
    case "log_stream": {
      return {
        ...base,
        primitive: "log_stream",
        query: {
          kind: "logs",
          source: { scope: "project" },
          limit: 50,
          time: { range: "1h" },
        },
        config: {
          columns: ["ts", "severity", "service", "body"],
          live: false,
          wrap: false,
        },
      };
    }
    case "entity_list": {
      const measure =
        ev1 && numField
          ? { name: numField.name, agg: "sum" as const, field: numField.id }
          : { name: "events", agg: "count" as const };
      return {
        ...base,
        primitive: "entity_list",
        query: {
          kind: "entities",
          source: { event: fallbackEventId },
          entity,
          measures: [measure],
          limit: 10,
          time: { range: "7d" },
        },
        config: {
          entity,
          columns: [
            {
              key: measure.name,
              label: numField?.label ?? "Events",
              format: numField?.type === "money" ? "currency_usd" : "number",
            },
          ],
          row_link: { to: "entity_timeline", entity, filters_from: ["time", "entity"] },
        },
      };
    }
    case "entity_timeline": {
      const query: EntityTimelineQuery = ev1
        ? {
            kind: "entity_timeline",
            source: { event: ev1.id },
            entity,
            limit: 25,
            order: "desc",
            time: { range: "24h" },
          }
        : {
            kind: "entity_timeline",
            source: { scope: "project" },
            entity,
            limit: 25,
            order: "desc",
            time: { range: "24h" },
          };
      return {
        ...base,
        primitive: "entity_timeline",
        query,
        config: {
          entity,
          ...(ev1 ? { event_types: [ev1.id] } : {}),
        },
      };
    }
    case "alert_list": {
      const rules = defaultAlertRuleIds(catalog);
      return {
        ...base,
        primitive: "alert_list",
        config: {
          ...(rules.length > 0 ? { rules } : {}),
          states: ["firing", "acknowledged"],
        },
      };
    }
    case "note": {
      const noteQuery: ScalarQuery = ev1
        ? {
            kind: "scalar",
            source: { event: ev1.id },
            measures: [{ name: "total", agg: "count" }],
            time: { range: "24h" },
          }
        : {
            kind: "scalar",
            source: { scope: "project" },
            measures: [{ name: "total", agg: "count" }],
            time: { range: "24h" },
          };
      return {
        ...base,
        primitive: "note",
        config: {
          text: "Observed events in selected window: {{total}}.",
          bindings: {
            total: {
              query: noteQuery,
              measure: "total",
              format: "number",
            },
          },
        },
      };
    }
  }
}
