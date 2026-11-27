import { createMemo } from "solid-js";
import type { LogCursor } from "../../api/logs.ts";
import type { NumberFormat } from "../charts/format.ts";
import type { PageControlState, QueryIr } from "../controls/index.ts";
import type { InspectItem } from "../inspect/index.ts";
import { AlertList, type AlertListState, type IncidentState } from "../primitives/alert_list/alert-list.tsx";
import { Bar, type BarState } from "../primitives/bar/bar.tsx";
import { Distribution, type DistributionState } from "../primitives/distribution/index.tsx";
import { EntityList, type EntityKind, type EntityListState } from "../primitives/entity_list/entity-list.tsx";
import { EntityTimeline, type EntityTimelineConfig, type EntityTimelineState } from "../primitives/entity_timeline/index.tsx";
import { Funnel, type FunnelState } from "../primitives/funnel/funnel.tsx";
import { Heatmap, type HeatmapState } from "../primitives/heatmap/heatmap.tsx";
import { LogStream, type LogColumn, type LogStreamState } from "../primitives/log_stream/log-stream.tsx";
import { MetricTile, type MetricTileState } from "../primitives/metric_tile/metric_tile.tsx";
import { Note, type NoteState } from "../primitives/note/note.tsx";
import { Retention, type RetentionState } from "../primitives/retention/retention.tsx";
import { Table, type TableColumn, type TableSort, type TableState } from "../primitives/table/table.tsx";
import { TimeSeries, type TimeSeriesState } from "../primitives/timeseries/index.ts";
import type { BuilderRegistryCatalog, ItemSpec, LogStreamColumnConfig } from "./spec.ts";

export type ResolvedItemRenderData = {
  readonly metric_tile?: MetricTileState;
  readonly timeseries?: TimeSeriesState;
  readonly bar?: BarState;
  readonly funnel?: FunnelState;
  readonly retention?: RetentionState;
  readonly distribution?: DistributionState;
  readonly heatmap?: HeatmapState;
  readonly table?: {
    readonly state: TableState<Record<string, unknown>>;
    readonly columns?: readonly TableColumn<Record<string, unknown>>[];
    readonly orderedBy?: TableSort;
    readonly pageSize?: number;
  };
  readonly log_stream?: LogStreamState;
  readonly logControls?: { readonly loadOlder: (cursor: LogCursor) => void; readonly loadingOlder: boolean };
  readonly entity_list?: EntityListState;
  readonly entity_timeline?: EntityTimelineState;
  readonly timelineConfig?: EntityTimelineConfig;
  readonly alert_list?: AlertListState;
  readonly note?: NoteState;
  readonly inspect?: InspectItem;
};

export type ItemDataResolver = (params: {
  readonly item: ItemSpec;
  readonly effectiveQuery: QueryIr | null;
  readonly controlState: PageControlState;
  readonly activeFilterSummary: string;
}) => ResolvedItemRenderData;

export type ItemRendererProps = {
  readonly item: ItemSpec;
  readonly catalog: BuilderRegistryCatalog;
  readonly data: ResolvedItemRenderData;
  readonly activeFilterSummary: string;
  readonly project?: { readonly org: string; readonly slug: string } | undefined;
  readonly now?: (() => number) | undefined;
};

function mapLogColumn(col: LogStreamColumnConfig): LogColumn {
  return col === "ts" ? "timestamp" : col;
}

function mapIncidentState(state: string): IncidentState | null {
  if (state === "firing" || state === "acknowledged" || state === "resolved") return state;
  if (state === "open" || state === "pending") return "firing";
  return null;
}

function toEntityKind(ref: string): EntityKind {
  return ref === "account" ? "account" : "actor";
}

export function ItemRenderer(props: ItemRendererProps) {
  const emptyReason = () => props.activeFilterSummary || "No matching records in the selected window.";

  const resolvedTableColumns = createMemo<readonly TableColumn<Record<string, unknown>>[]>(() => {
    if (props.item.primitive !== "table") return [];
    if (props.data.table?.columns) return props.data.table.columns;
    return props.item.config.columns.map((col) => {
      if (col.format) {
        return {
          id: col.key,
          label: col.label ?? col.key,
          kind: "number" as const,
          format: col.format as NumberFormat,
          value: (row: Record<string, unknown>) => {
            const val = row[col.key];
            return typeof val === "number" ? val : null;
          },
        };
      }
      return {
        id: col.key,
        label: col.label ?? col.key,
        kind: "text" as const,
        value: (row: Record<string, unknown>) => {
          const val = row[col.key];
          return val === null || val === undefined ? null : String(val);
        },
      };
    });
  });

  return (() => {
    const item = props.item;
    switch (item.primitive) {
      case "metric_tile":
        return (
          <MetricTile
            title={item.title}
            config={{
              format: item.config.format ?? "number",
              compare: item.config.compare ?? "previous_period",
              good_direction: item.config.good_direction ?? "up",
            }}
            state={props.data.metric_tile ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      case "timeseries":
        return (
          <TimeSeries
            title={item.title}
            config={{
              style: item.config.style ?? "area",
              stack: item.config.stack ?? false,
              y_format: item.config.y_format ?? "number",
              annotations: item.config.annotations ? [...item.config.annotations] : [],
            }}
            state={props.data.timeseries ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      case "bar":
        return (
          <Bar
            title={item.title}
            orientation={item.config.orientation ?? "horizontal"}
            format={item.config.format ?? "number"}
            state={props.data.bar ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      case "funnel":
        return (
          <Funnel
            title={item.title}
            window={item.config.window ?? item.query.window}
            state={props.data.funnel ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      case "retention": {
        const role = item.query.entity;
        return (
          <Retention
            title={item.title}
            config={{
              period: item.query.period,
              entity: role === "account" ? "accounts" : role === "actor" || role === undefined ? "actors" : "entities",
              periods_shown: item.config.periods_shown ?? item.query.periods,
            }}
            state={props.data.retention ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      }
      case "distribution":
        return (
          <Distribution
            title={item.title}
            field={item.query.field}
            format={item.config.format ?? "number"}
            state={props.data.distribution ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      case "heatmap":
        return (
          <Heatmap
            title={item.title}
            config={{
              x: item.config.x,
              y: item.config.y,
              scale: item.config.scale ?? "linear",
              format: item.config.format ?? "number",
            }}
            state={props.data.heatmap ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      case "table": {
        const sort = item.config.sort
          ? {
              column: item.config.sort.column,
              direction: item.config.sort.direction === "asc" ? ("ascending" as const) : ("descending" as const),
            }
          : undefined;
        return (
          <Table
            label={item.title}
            columns={resolvedTableColumns()}
            {...(sort ? { sort } : {})}
            {...(props.data.table?.orderedBy ? { orderedBy: props.data.table.orderedBy } : {})}
            {...(props.data.table?.pageSize ? { pageSize: props.data.table.pageSize } : {})}
            state={props.data.table?.state ?? { kind: "empty", reason: emptyReason() }}
          />
        );
      }
      case "log_stream": {
        const cols = (item.config.columns ?? ["ts", "severity", "service", "body"])
          .map(mapLogColumn);
        return (
          <LogStream
            title={item.title}
            config={{
              columns: cols.length > 0 ? cols : ["timestamp", "severity", "service", "body"],
              live: item.config.live ?? false,
              wrap: item.config.wrap ?? false,
            }}
            state={props.data.log_stream ?? { kind: "empty", filter: emptyReason() }}
            {...(props.data.logControls ? {
              onLoadOlder: props.data.logControls.loadOlder, loadingOlder: props.data.logControls.loadingOlder,
            } : {})}
          />
        );
      }
      case "entity_list": {
        const kind = toEntityKind(item.config.entity);
        return (
          <EntityList
            title={item.title}
            config={{
              entity: kind,
              columns: item.config.columns.map((c) => ({
                measure: c.key,
                label: c.label ?? c.key,
                format: c.format ?? "number",
              })),
              row_link: item.config.row_link?.to === "entity_timeline" ? "entity_timeline" : null,
            }}
            state={props.data.entity_list ?? { kind: "empty", filter: emptyReason() }}
            authorizedEntityHref={(entity, id) => {
              const proj = props.project;
              if (!proj) return null;
              return `/${proj.org}/${proj.slug}/events/entities/${entity}/${encodeURIComponent(id)}`;
            }}
          />
        );
      }
      case "entity_timeline": {
        const kind = toEntityKind(item.config.entity);
        const eventTypes = props.catalog.events
          .filter((ev) => !item.config.event_types || item.config.event_types.includes(ev.id))
          .map((ev) => ({ id: ev.id, name: ev.label }));
        return (
          <EntityTimeline
            title={item.title}
            config={props.data.timelineConfig ?? {
              entity: { kind, id: item.query.entity_value ?? "selected" },
              event_types: eventTypes,
            }}
            state={props.data.entity_timeline ?? { kind: "empty", filter: emptyReason() }}
          />
        );
      }
      case "alert_list": {
        const states = Array.from(
          new Set(
            (item.config.states ?? ["firing", "acknowledged"])
              .map(mapIncidentState)
              .filter((s): s is IncidentState => s !== null),
          ),
        );
        return (
          <AlertList
            title={item.title}
            config={{
              rules: item.config.rules ? [...item.config.rules] : [],
              states: states.length > 0 ? states : ["firing", "acknowledged"],
            }}
            state={props.data.alert_list ?? { kind: "empty" }}
            project={props.project ?? { org: "org", slug: "project" }}
            now={props.now ? props.now() : Date.now()}
          />
        );
      }
      case "note": {
        const bindings = item.config.bindings
          ? Object.entries(item.config.bindings).map(([name, binding]) => ({ name, format: binding.format }))
          : [];
        return (
          <Note
            config={{ text: item.config.text, bindings }}
            state={props.data.note ?? { kind: "ready", values: {} }}
          />
        );
      }
    }
  })();
}
