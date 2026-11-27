import { use } from "echarts/core";
import { MarkAreaComponent, MarkLineComponent } from "echarts/components";

export const ANNOTATION_SOURCES = ["deploys", "alerts", "parser_changes"] as const;
export type AnnotationSource = (typeof ANNOTATION_SOURCES)[number];

export const ANNOTATION_SOURCE_LABELS: Readonly<Record<AnnotationSource, string>> = {
  deploys: "Deploys",
  alerts: "Alert incidents",
  parser_changes: "Parser changes",
};

/** Section 12: a chart draws at most 50 annotations and collapses the rest into counts. */
export const MAX_CHART_ANNOTATIONS = 50;

/** Section 12: deploys deduplicate by service and commit within 10 minutes. */
export const DEPLOY_DEDUP_WINDOW_MS = 10 * 60_000;

export type DeployOrigin = "deployment_status" | "push" | "first_release_record";
export type IncidentSeverity = "info" | "warning" | "critical";

export type DeployAnnotationInput = {
  readonly id: string;
  readonly kind: "deploys";
  readonly timestamp: number | string;
  readonly release: string;
  readonly service?: string | undefined;
  readonly commitSha?: string | undefined;
  readonly commitUrl?: string | undefined;
  readonly origin?: DeployOrigin | undefined;
  readonly label?: string | undefined;
};

export type AlertIncidentAnnotationInput = {
  readonly id: string;
  readonly kind: "alerts";
  readonly openedAt: number | string;
  readonly resolvedAt?: number | string | null | undefined;
  readonly ruleId: string;
  readonly ruleName: string;
  readonly severity: IncidentSeverity;
  readonly eventTypes?: readonly string[] | undefined;
  readonly projectWide?: boolean | undefined;
  /** Section 12: test incidents never appear on charts. */
  readonly isTest?: boolean | undefined;
  readonly incidentUrl?: string | undefined;
};

export type ParserChangeAnnotationInput = {
  readonly id: string;
  readonly kind: "parser_changes";
  readonly timestamp: number | string;
  readonly specVersion: string | number;
  readonly templateId?: string | undefined;
  readonly eventTypes?: readonly string[] | undefined;
  readonly summary: string;
  readonly diffUrl?: string | undefined;
};

export type DashboardAnnotation =
  | DeployAnnotationInput
  | AlertIncidentAnnotationInput
  | ParserChangeAnnotationInput;

type NormalizedBase = {
  readonly id: string;
  readonly timestampMs: number;
  readonly iso: string;
  readonly label: string;
  readonly href?: string | undefined;
};

export type NormalizedDeployAnnotation = NormalizedBase & {
  readonly kind: "deploys";
  readonly release: string;
  readonly service?: string | undefined;
  readonly commitSha?: string | undefined;
  readonly origin?: DeployOrigin | undefined;
};

export type NormalizedAlertAnnotation = NormalizedBase & {
  readonly kind: "alerts";
  readonly ruleId: string;
  readonly ruleName: string;
  readonly severity: IncidentSeverity;
  readonly openedAtMs: number;
  readonly resolvedAtMs: number | null;
  readonly resolvedIso: string | null;
  readonly ongoing: boolean;
};

export type NormalizedParserChangeAnnotation = NormalizedBase & {
  readonly kind: "parser_changes";
  readonly specVersion: string;
  readonly templateId?: string | undefined;
  readonly summary: string;
};

export type NormalizedAnnotation =
  | NormalizedDeployAnnotation
  | NormalizedAlertAnnotation
  | NormalizedParserChangeAnnotation;

export type PreparedAnnotations = {
  readonly enabledSources: readonly AnnotationSource[];
  readonly totalMatched: number;
  readonly deduplicatedDeploys: number;
  readonly excludedTestIncidents: number;
  readonly visible: readonly NormalizedAnnotation[];
  readonly collapsedCount: number;
  readonly collapsedByKind: Readonly<Record<AnnotationSource, number>>;
};

export type PrepareAnnotationsOptions = {
  readonly enabledSources?: readonly AnnotationSource[] | undefined;
  /** Event types queried by the item; filters alert incidents (unless projectWide) and parser changes. */
  readonly itemEventTypes?: readonly string[] | undefined;
  readonly range?: { readonly minMs?: number | undefined; readonly maxMs?: number | undefined } | undefined;
  readonly maxVisible?: number | undefined;
  readonly dedupWindowMs?: number | undefined;
};

/**
 * Structural match for the in-flight `TimeSeriesAnnotation` contract in
 * `web/src/dashboard/primitives/timeseries/option.ts`, allowing integration via adapter
 * without modifying the timeseries primitive.
 */
export type TimeSeriesAnnotationCompat = {
  readonly id: string;
  readonly kind: AnnotationSource;
  readonly timestamp: number;
  readonly label: string;
  readonly href?: string | undefined;
};

export type TimeSeriesPointCompat = {
  readonly timestamp: number | string;
  readonly value: number | null;
};

export type TimeSeriesSeriesCompat = {
  readonly id: string;
  readonly name: string;
  readonly points: readonly TimeSeriesPointCompat[];
};

export type TimeSeriesDataCompat = {
  readonly series: readonly TimeSeriesSeriesCompat[];
  readonly annotations?: readonly TimeSeriesAnnotationCompat[] | undefined;
};

export type AnnotationMarkLineItem = {
  name: string;
  xAxis: number;
  lineStyle?: { color?: string; type?: "dashed" | "dotted" | "solid"; width?: number };
};

export type AnnotationMarkAreaItem = [
  {
    name: string;
    xAxis: number;
    itemStyle?: { color: string };
  },
  {
    xAxis: number;
  },
];

export type AnnotationChartMarks = {
  markLine?: {
    silent: true;
    symbol: [string, string];
    lineStyle: { type: "dashed"; width: number };
    label: {
      show: true;
      position: "insideEndTop";
      formatter: "{b}";
      fontSize: number;
    };
    data: AnnotationMarkLineItem[];
  };
  markArea?: {
    silent: true;
    label: {
      show: true;
      position: "insideTopLeft";
      fontSize: number;
    };
    data: AnnotationMarkAreaItem[];
  };
};

let chartComponentsRegistered = false;

/**
 * Registers ECharts MarkLine and MarkArea components additively so shaded alert incident
 * spans and vertical deploy/parser-change lines render without modifying `charts/chart.tsx`.
 */
export function registerAnnotationChartComponents(): void {
  if (chartComponentsRegistered) return;
  use([MarkLineComponent, MarkAreaComponent]);
  chartComponentsRegistered = true;
}

export function safeAnnotationHref(input: string | undefined): string | undefined {
  if (!input) return undefined;
  if (/[\s\\\p{Cc}]/u.test(input)) return undefined;
  if (input.startsWith("/") && !input.startsWith("//")) return input;
  if (!/^https?:\/\//i.test(input) || !URL.canParse(input)) return undefined;
  const parsed = new URL(input);
  return parsed.username || parsed.password ? undefined : parsed.href;
}

function parseMs(timestamp: number | string | null | undefined): number | null {
  if (timestamp === null || timestamp === undefined) return null;
  if (typeof timestamp === "number") return Number.isFinite(timestamp) ? timestamp : null;
  const parsed = Date.parse(timestamp);
  return Number.isFinite(parsed) ? parsed : null;
}

function sharesEventType(
  itemEventTypes: readonly string[] | undefined,
  annotationEventTypes: readonly string[] | undefined,
): boolean {
  if (!itemEventTypes || itemEventTypes.length === 0) return true;
  if (!annotationEventTypes || annotationEventTypes.length === 0) return false;
  const itemSet = new Set(itemEventTypes);
  return annotationEventTypes.some((eventType) => itemSet.has(eventType));
}

function overlapsRange(
  startMs: number,
  endMs: number | null,
  range: PrepareAnnotationsOptions["range"],
): boolean {
  if (!range) return true;
  if (range.maxMs !== undefined && startMs > range.maxMs) return false;
  if (range.minMs !== undefined) {
    if (endMs !== null && endMs < range.minMs) return false;
    if (endMs === null && startMs < range.minMs) return false;
  }
  return true;
}

export function prepareAnnotations(
  raw: readonly DashboardAnnotation[],
  options: PrepareAnnotationsOptions = {},
): PreparedAnnotations {
  const enabledSources: readonly AnnotationSource[] =
    options.enabledSources !== undefined
      ? ANNOTATION_SOURCES.filter((source) => options.enabledSources!.includes(source))
      : ANNOTATION_SOURCES;
  const enabledSet = new Set<AnnotationSource>(enabledSources);
  const maxVisible = Math.max(0, Math.floor(options.maxVisible ?? MAX_CHART_ANNOTATIONS));
  const dedupWindowMs = Math.max(0, options.dedupWindowMs ?? DEPLOY_DEDUP_WINDOW_MS);

  let excludedTestIncidents = 0;
  const normalized: NormalizedAnnotation[] = [];

  for (const item of raw) {
    if (item.kind === "alerts" && item.isTest) {
      excludedTestIncidents += 1;
      continue;
    }
    if (!enabledSet.has(item.kind)) continue;

    switch (item.kind) {
      case "deploys": {
        const timestampMs = parseMs(item.timestamp);
        if (timestampMs === null) continue;
        if (!overlapsRange(timestampMs, timestampMs, options.range)) continue;
        const label =
          item.label ??
          (item.service ? `${item.release} (${item.service})` : item.release);
        normalized.push({
          id: item.id,
          kind: "deploys",
          timestampMs,
          iso: new Date(timestampMs).toISOString(),
          label,
          release: item.release,
          service: item.service,
          commitSha: item.commitSha,
          origin: item.origin,
          href: safeAnnotationHref(item.commitUrl),
        });
        break;
      }

      case "alerts": {
        if (!item.projectWide && options.itemEventTypes !== undefined
          && (options.itemEventTypes.length === 0 || !sharesEventType(options.itemEventTypes, item.eventTypes))) {
          continue;
        }
        const openedAtMs = parseMs(item.openedAt);
        if (openedAtMs === null) continue;
        const rawResolved = parseMs(item.resolvedAt);
        const resolvedAtMs = rawResolved !== null && rawResolved >= openedAtMs ? rawResolved : null;
        if (
          !overlapsRange(
            openedAtMs,
            resolvedAtMs ?? options.range?.maxMs ?? openedAtMs,
            options.range,
          )
        ) {
          continue;
        }
        normalized.push({
          id: item.id,
          kind: "alerts",
          timestampMs: openedAtMs,
          iso: new Date(openedAtMs).toISOString(),
          label: `${item.ruleName} (${item.severity})`,
          ruleId: item.ruleId,
          ruleName: item.ruleName,
          severity: item.severity,
          openedAtMs,
          resolvedAtMs,
          resolvedIso: resolvedAtMs !== null ? new Date(resolvedAtMs).toISOString() : null,
          ongoing: resolvedAtMs === null,
          href: safeAnnotationHref(item.incidentUrl),
        });
        break;
      }

      case "parser_changes": {
        if (item.eventTypes && !sharesEventType(options.itemEventTypes, item.eventTypes)) {
          continue;
        }
        const timestampMs = parseMs(item.timestamp);
        if (timestampMs === null) continue;
        if (!overlapsRange(timestampMs, timestampMs, options.range)) continue;
        const specVersion = String(item.specVersion);
        normalized.push({
          id: item.id,
          kind: "parser_changes",
          timestampMs,
          iso: new Date(timestampMs).toISOString(),
          label: `Parser v${specVersion}: ${item.summary}`,
          specVersion,
          templateId: item.templateId,
          summary: item.summary,
          href: safeAnnotationHref(item.diffUrl),
        });
        break;
      }
    }
  }

  normalized.sort((a, b) => a.timestampMs - b.timestampMs || a.id.localeCompare(b.id));

  // Section 12: deduplicate deploys by (service, commitSha) within 10 minutes.
  const deduped: NormalizedAnnotation[] = [];
  const lastDeployByKey = new Map<string, number>();
  let deduplicatedDeploys = 0;

  for (const annotation of normalized) {
    if (annotation.kind === "deploys" && annotation.commitSha) {
      const key = `${annotation.service ?? ""}\0${annotation.commitSha.toLowerCase()}`;
      const previous = lastDeployByKey.get(key);
      if (previous !== undefined && annotation.timestampMs - previous <= dedupWindowMs) {
        deduplicatedDeploys += 1;
        continue;
      }
      lastDeployByKey.set(key, annotation.timestampMs);
    }
    deduped.push(annotation);
  }

  const visible = deduped.slice(0, maxVisible);
  const collapsed = deduped.slice(maxVisible);
  const collapsedByKind: Record<AnnotationSource, number> = {
    deploys: 0,
    alerts: 0,
    parser_changes: 0,
  };
  for (const entry of collapsed) {
    collapsedByKind[entry.kind] += 1;
  }

  return {
    enabledSources,
    totalMatched: deduped.length,
    deduplicatedDeploys,
    excludedTestIncidents,
    visible,
    collapsedCount: collapsed.length,
    collapsedByKind,
  };
}

/**
 * Converts prepared annotations into the exact `TimeSeriesAnnotation` shape expected by
 * the in-flight `TimeSeries` primitive's `TimeSeriesData.annotations`.
 */
export function toTimeSeriesAnnotations(
  prepared: PreparedAnnotations,
): readonly TimeSeriesAnnotationCompat[] {
  return prepared.visible.map((annotation) => ({
    id: annotation.id,
    kind: annotation.kind,
    timestamp: annotation.timestampMs,
    label: annotation.label,
    ...(annotation.href ? { href: annotation.href } : {}),
  }));
}

/**
 * Non-mutating adapter that attaches prepared annotations to a `TimeSeriesData` object
 * matching the in-flight timeseries contract, and returns the rich `PreparedAnnotations`
 * for `<AnnotationOverlayBar />` (via `TimeSeriesSlots.footer`) and `<InspectDrawer />`.
 */
export function adaptTimeSeriesData<T extends TimeSeriesDataCompat>(
  data: T,
  rawAnnotations: readonly DashboardAnnotation[],
  options: PrepareAnnotationsOptions = {},
): {
  readonly data: T & { readonly annotations: readonly TimeSeriesAnnotationCompat[] };
  readonly prepared: PreparedAnnotations;
} {
  const prepared = prepareAnnotations(rawAnnotations, options);
  return {
    data: {
      ...data,
      annotations: toTimeSeriesAnnotations(prepared),
    },
    prepared,
  };
}

const SEVERITY_FILL: Readonly<Record<IncidentSeverity, string>> = {
  critical: "rgba(205, 58, 49, 0.16)",
  warning: "rgba(196, 132, 24, 0.16)",
  info: "rgba(67, 97, 238, 0.14)",
};

const LINE_COLORS: Readonly<Record<"deploys" | "parser_changes" | "alerts", string>> = {
  deploys: "#0072b2",
  parser_changes: "#9a3975",
  alerts: "#c23b22",
};

/**
 * Builds ECharts markLine (vertical lines for deploys and parser changes) and markArea
 * (shaded spans for alert incidents from opening to resolution) overlays.
 */
export function buildAnnotationChartMarks(
  prepared: Pick<PreparedAnnotations, "visible">,
  domainMaxMs?: number,
  domainMinMs?: number,
): AnnotationChartMarks {
  const lineData: AnnotationMarkLineItem[] = [];
  const areaData: AnnotationMarkAreaItem[] = [];

  for (const annotation of prepared.visible) {
    if (annotation.kind === "alerts") {
      const startMs = Math.max(annotation.openedAtMs, domainMinMs ?? -Infinity);
      const endMs = Math.min(annotation.resolvedAtMs ?? domainMaxMs ?? startMs, domainMaxMs ?? Infinity);
      if (endMs > startMs) {
        areaData.push([
          {
            name: annotation.label,
            xAxis: startMs,
            itemStyle: { color: SEVERITY_FILL[annotation.severity] },
          },
          { xAxis: endMs },
        ]);
      } else {
        lineData.push({
          name: annotation.label,
          xAxis: startMs,
          lineStyle: { color: LINE_COLORS.alerts, type: "dashed", width: 1.5 },
        });
      }
      continue;
    }

    lineData.push({
      name: annotation.label,
      xAxis: annotation.timestampMs,
      lineStyle: {
        color: LINE_COLORS[annotation.kind],
        type: annotation.kind === "deploys" ? "dashed" : "dotted",
        width: 1.5,
      },
    });
  }

  return {
    ...(lineData.length > 0
      ? {
          markLine: {
            silent: true as const,
            symbol: ["none", "none"] as [string, string],
            lineStyle: { type: "dashed" as const, width: 1.5 },
            label: {
              show: true as const,
              position: "insideEndTop" as const,
              formatter: "{b}" as const,
              fontSize: 11,
            },
            data: lineData,
          },
        }
      : {}),
    ...(areaData.length > 0
      ? {
          markArea: {
            silent: true as const,
            label: {
              show: true as const,
              position: "insideTopLeft" as const,
              fontSize: 11,
            },
            data: areaData,
          },
        }
      : {}),
  };
}
