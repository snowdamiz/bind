import { projectPath } from "../../lib/paths.ts";
import {
  addFilter,
  encodeFilters,
  MAX_FILTERS,
  MAX_IN_VALUES,
  TEXT_FIELDS,
  textProblem,
  type LogFilter,
  type TextField,
} from "../../logs/filters.ts";
import { DEFAULT_PRESET, findPreset, formatInstant, parseInstant } from "../../logs/time.ts";

export const LINK_FILTER_SOURCES = ["time", "group", "entity", "scope", "filters"] as const;
export type LinkFilterSource = (typeof LINK_FILTER_SOURCES)[number];

export type EntityRef = "actor" | "account" | `ent_${string}`;

export type LogsItemLink = {
  readonly to: "logs";
  readonly filters_from?: readonly LinkFilterSource[] | undefined;
};

export type EntityTimelineItemLink = {
  readonly to: "entity_timeline";
  readonly entity?: string | undefined;
  readonly filters_from?: readonly LinkFilterSource[] | undefined;
};

export type PageItemLink = {
  readonly to: "page";
  readonly page: string;
  readonly filters_from?: readonly LinkFilterSource[] | undefined;
};

export type ItemLink = LogsItemLink | EntityTimelineItemLink | PageItemLink;

export type DrillDownProject = {
  readonly slug: string;
  readonly org: { readonly slug: string };
};

export type DrillDownTime =
  | { readonly kind: "relative"; readonly range: string }
  | { readonly kind: "absolute"; readonly from: string; readonly until: string }
  | { readonly kind: "bucket"; readonly startMs: number; readonly endMs: number };

export type DrillDownFilterOp = "eq" | "ne" | "in" | "gt" | "gte" | "lt" | "lte" | "contains" | "exists";

export type DrillDownFilterValue =
  | string
  | number
  | boolean
  | readonly (string | number | boolean)[]
  | null
  | undefined;

export type DrillDownFilter = {
  readonly field: string;
  readonly op: DrillDownFilterOp;
  readonly value?: DrillDownFilterValue;
};

export type DrillDownScope = {
  readonly env?: string | undefined;
  readonly service?: string | undefined;
  readonly release?: string | undefined;
};

export type DrillDownContext = {
  readonly project: DrillDownProject;
  readonly time?: DrillDownTime | undefined;
  readonly group?: { readonly field: string; readonly value: string | number } | undefined;
  readonly entity?: { readonly kind: string; readonly id: string } | undefined;
  readonly scope?: DrillDownScope | undefined;
  readonly filters?: readonly DrillDownFilter[] | undefined;
  /** Deterministic reference clock in epoch ms for translating non-preset relative ranges to [from, until). */
  readonly nowMs?: number | undefined;
};

export type ResolvedLogsDrillDown = {
  readonly kind: "logs";
  readonly href: string;
  readonly label: string;
  readonly filters: readonly LogFilter[];
  readonly appliedSources: readonly LinkFilterSource[];
  readonly droppedFilters: readonly string[];
  readonly timeLabel?: string | undefined;
};

export type ResolvedEntityTimelineDrillDown = {
  readonly kind: "entity_timeline";
  readonly href: string;
  readonly label: string;
  readonly entityKind: string;
  readonly entityId: string;
  readonly filters: readonly DrillDownFilter[];
  readonly appliedSources: readonly LinkFilterSource[];
};

export type ResolvedPageDrillDown = {
  readonly kind: "page";
  readonly href: string;
  readonly label: string;
  readonly pageId: string;
  readonly filters: readonly DrillDownFilter[];
  readonly appliedSources: readonly LinkFilterSource[];
};

export type ResolvedDrillDown =
  | ResolvedLogsDrillDown
  | ResolvedEntityTimelineDrillDown
  | ResolvedPageDrillDown;

const SAFE_SEGMENT = /^[A-Za-z0-9._-]+$/;
const PAGE_ID_PATTERN = /^pg_[0-9A-Za-z]{4,64}$/;
const ENTITY_ID_PATTERN = /^ent_[0-9A-Za-z]{4,64}$/;
const RELATIVE_DURATION = /^([1-9][0-9]*)(s|m|h|d|w)$/;

const UNIT_MS: Record<string, number> = {
  s: 1_000,
  m: 60_000,
  h: 3_600_000,
  d: 86_400_000,
  w: 7 * 86_400_000,
};

function isValidProject(project: DrillDownProject): boolean {
  const org = project.org.slug;
  const slug = project.slug;
  return (
    SAFE_SEGMENT.test(org) &&
    SAFE_SEGMENT.test(slug) &&
    org !== "." &&
    org !== ".." &&
    slug !== "." &&
    slug !== ".."
  );
}

export function isValidEntityKind(kind: string): kind is EntityRef {
  return kind === "actor" || kind === "account" || ENTITY_ID_PATTERN.test(kind);
}

export function isValidEntityValue(value: string): boolean {
  return value !== "." && value !== ".." && value.length > 0
    && [...value].length <= 256 && !/[\p{Cc}\p{Cs}/\\]/u.test(value);
}

function isTextField(field: string): field is TextField {
  return (TEXT_FIELDS as readonly string[]).includes(field);
}

function parseRelativeDurationMs(range: string): number | null {
  const match = RELATIVE_DURATION.exec(range);
  if (!match) return null;
  const amount = Number(match[1]);
  const unit = UNIT_MS[match[2] ?? ""];
  if (!Number.isSafeInteger(amount) || !unit) return null;
  const total = amount * unit;
  return Number.isSafeInteger(total) ? total : null;
}

function toLogFilter(filter: DrillDownFilter): LogFilter | null {
  if (filter.op === "exists") return null;

  if (isTextField(filter.field)) {
    if (filter.op === "in") {
      if (!Array.isArray(filter.value) || filter.value.length === 0) return null;
      const values: string[] = [];
      for (const entry of filter.value) {
        if (typeof entry !== "string" || textProblem(entry)) return null;
        if (!values.includes(entry)) values.push(entry);
        if (values.length > MAX_IN_VALUES) return null;
      }
      return { field: filter.field, op: "in", value: values };
    }
    if (typeof filter.value !== "string" || textProblem(filter.value)) return null;
    return { field: filter.field, op: filter.op, value: filter.value };
  }

  if (filter.field === "severity") {
    if (filter.op === "contains") return null;
    if (filter.op === "in") {
      if (!Array.isArray(filter.value) || filter.value.length === 0) return null;
      const values: number[] = [];
      for (const entry of filter.value) {
        const numeric = typeof entry === "number" ? entry : typeof entry === "string" && /^\d{1,3}$/.test(entry) ? Number(entry) : NaN;
        if (!Number.isInteger(numeric) || numeric < 0 || numeric > 255) return null;
        if (!values.includes(numeric)) values.push(numeric);
        if (values.length > MAX_IN_VALUES) return null;
      }
      return { field: "severity", op: "in", value: values };
    }
    const numeric =
      typeof filter.value === "number"
        ? filter.value
        : typeof filter.value === "string" && /^\d{1,3}$/.test(filter.value)
          ? Number(filter.value)
          : NaN;
    if (!Number.isInteger(numeric) || numeric < 0 || numeric > 255) return null;
    return { field: "severity", op: filter.op, value: numeric };
  }

  return null;
}

function formatFilterSummary(filter: DrillDownFilter): string {
  if (filter.op === "exists") return `${filter.field} exists`;
  const value = Array.isArray(filter.value) ? filter.value.join(", ") : String(filter.value ?? "");
  return `${filter.field} ${filter.op} ${value}`;
}

function appendQuery(basePath: string, params: URLSearchParams): string {
  const qs = params.toString();
  return qs ? `${basePath}?${qs}` : basePath;
}

function applyTimeParams(
  params: URLSearchParams,
  time: DrillDownTime | undefined,
  nowMs: number | undefined,
  strictLogsPresets: boolean,
): string | undefined {
  if (!time) return undefined;

  if (time.kind === "relative") {
    const preset = findPreset(time.range);
    if (preset) {
      if (!strictLogsPresets || preset.id !== DEFAULT_PRESET) {
        params.set("range", preset.id);
      }
      return preset.label;
    }
    const durationMs = parseRelativeDurationMs(time.range);
    if (durationMs === null) return undefined;
    if (strictLogsPresets) {
      const endMs = nowMs ?? Date.now();
      const startMs = Math.max(0, endMs - durationMs);
      params.set("from", new Date(startMs).toISOString());
      params.set("until", new Date(endMs).toISOString());
      return `Last ${time.range}`;
    }
    params.set("range", time.range);
    return `Last ${time.range}`;
  }

  if (time.kind === "absolute") {
    const fromNs = parseInstant(time.from);
    const untilNs = parseInstant(time.until);
    if (fromNs === null || untilNs === null || fromNs >= untilNs) return undefined;
    params.set("from", formatInstant(fromNs));
    params.set("until", formatInstant(untilNs));
    return `${formatInstant(fromNs)} to ${formatInstant(untilNs)}`;
  }

  if (
    Number.isFinite(time.startMs) &&
    Number.isFinite(time.endMs) &&
    time.startMs >= 0 &&
    time.endMs > time.startMs
  ) {
    const from = new Date(time.startMs).toISOString();
    const until = new Date(time.endMs).toISOString();
    params.set("from", from);
    params.set("until", until);
    return `${from} to ${until}`;
  }

  return undefined;
}

function encodeGenericFilter(filter: DrillDownFilter): string[] {
  if (filter.op === "exists") {
    return [`${filter.field}:exists:${filter.value === false ? "false" : "true"}`];
  }
  if (filter.op === "in" && Array.isArray(filter.value)) {
    return filter.value.map((entry) => `${filter.field}:in:${String(entry)}`);
  }
  return [`${filter.field}:${filter.op}:${String(filter.value ?? "")}`];
}

function collectGenericFilters(
  sources: ReadonlySet<LinkFilterSource>,
  context: DrillDownContext,
): { filters: DrillDownFilter[]; applied: LinkFilterSource[] } {
  const filters: DrillDownFilter[] = [];
  const applied: LinkFilterSource[] = [];

  if (sources.has("scope") && context.scope) {
    let added = false;
    for (const key of TEXT_FIELDS) {
      const value = context.scope[key];
      if (value !== undefined && value !== "") {
        filters.push({ field: key, op: "eq", value });
        added = true;
      }
    }
    if (added) applied.push("scope");
  }

  if (sources.has("group") && context.group) {
    filters.push({ field: context.group.field, op: "eq", value: context.group.value });
    applied.push("group");
  }

  if (sources.has("filters") && context.filters?.length) {
    filters.push(...context.filters);
    applied.push("filters");
  }

  return { filters, applied };
}

export function resolveDrillDown(link: ItemLink, context: DrillDownContext): ResolvedDrillDown | null {
  if (!isValidProject(context.project)) return null;
  const sources = new Set<LinkFilterSource>(link.filters_from ?? ["time", "scope", "group"]);

  switch (link.to) {
    case "logs": {
      const params = new URLSearchParams();
      const appliedSources: LinkFilterSource[] = [];
      const droppedFilters: string[] = [];
      let logFilters: LogFilter[] = [];

      const pushFilter = (candidate: DrillDownFilter): boolean => {
        const converted = toLogFilter(candidate);
        if (!converted) {
          droppedFilters.push(formatFilterSummary(candidate));
          return false;
        }
        const before = logFilters;
        if (before.length >= MAX_FILTERS && !before.some((f) => f.field === converted.field && f.op === "eq" && converted.op === "eq")) {
          droppedFilters.push(formatFilterSummary(candidate));
          return false;
        }
        logFilters = addFilter(before, converted);
        return true;
      };

      const timeLabel = sources.has("time")
        ? applyTimeParams(params, context.time, context.nowMs, true)
        : undefined;
      if (timeLabel) appliedSources.push("time");

      if (sources.has("scope") && context.scope) {
        let addedScope = false;
        for (const field of TEXT_FIELDS) {
          const value = context.scope[field];
          if (value !== undefined && value !== "") {
            if (pushFilter({ field, op: "eq", value })) addedScope = true;
          }
        }
        if (addedScope) appliedSources.push("scope");
      }

      if (sources.has("group") && context.group) {
        if (pushFilter({ field: context.group.field, op: "eq", value: context.group.value })) {
          appliedSources.push("group");
        }
      }

      if (sources.has("filters") && context.filters?.length) {
        let addedFilter = false;
        for (const filter of context.filters) {
          if (pushFilter(filter)) addedFilter = true;
        }
        if (addedFilter) appliedSources.push("filters");
      }

      for (const encoded of encodeFilters(logFilters)) {
        params.append("f", encoded);
      }

      const base = projectPath(context.project, "logs");
      const href = appendQuery(base, params);
      const label =
        context.group
          ? `Open logs for ${context.group.field} = ${String(context.group.value)}`
          : "Open filtered log stream";

      return {
        kind: "logs",
        href,
        label,
        filters: logFilters,
        appliedSources,
        droppedFilters,
        timeLabel,
      };
    }

    case "entity_timeline": {
      const entityKind = link.entity ?? context.entity?.kind ?? "actor";
      const entityId = context.entity?.id;
      if (!entityId || !isValidEntityKind(entityKind) || !isValidEntityValue(entityId)) {
        return null;
      }

      const params = new URLSearchParams();
      const appliedSources: LinkFilterSource[] = ["entity"];
      const timeLabel = sources.has("time")
        ? applyTimeParams(params, context.time, context.nowMs, false)
        : undefined;
      if (timeLabel) appliedSources.push("time");

      const { filters, applied } = collectGenericFilters(sources, context);
      appliedSources.push(...applied);
      for (const filter of filters) {
        for (const encoded of encodeGenericFilter(filter)) {
          params.append("f", encoded);
        }
      }

      const base = `${projectPath(context.project, "events")}/entities/${encodeURIComponent(entityKind)}/${encodeURIComponent(entityId)}`;
      return {
        kind: "entity_timeline",
        href: appendQuery(base, params),
        label: `Open ${entityKind} timeline for ${entityId}`,
        entityKind,
        entityId,
        filters,
        appliedSources,
      };
    }

    case "page": {
      if (!PAGE_ID_PATTERN.test(link.page)) return null;

      const params = new URLSearchParams();
      const appliedSources: LinkFilterSource[] = [];
      const timeLabel = sources.has("time")
        ? applyTimeParams(params, context.time, context.nowMs, false)
        : undefined;
      if (timeLabel) appliedSources.push("time");

      const { filters, applied } = collectGenericFilters(sources, context);
      appliedSources.push(...applied);

      if (sources.has("entity") && context.entity && isValidEntityKind(context.entity.kind) && isValidEntityValue(context.entity.id)) {
        params.set("entity_kind", context.entity.kind);
        params.set("entity_id", context.entity.id);
        appliedSources.push("entity");
      }

      for (const filter of filters) {
        for (const encoded of encodeGenericFilter(filter)) {
          params.append("f", encoded);
        }
      }

      const base = `${projectPath(context.project, "dashboards")}/${encodeURIComponent(link.page)}`;
      return {
        kind: "page",
        href: appendQuery(base, params),
        label: `Open dashboard page ${link.page}`,
        pageId: link.page,
        filters,
        appliedSources,
      };
    }
  }
}

export function describeLinkDestination(link: ItemLink): string {
  switch (link.to) {
    case "logs":
      return "Filtered log stream";
    case "entity_timeline":
      return link.entity ? `Entity timeline (${link.entity})` : "Entity timeline";
    case "page":
      return `Dashboard page (${link.page})`;
  }
}

/**
 * Adapter that fits `TableProps["rowLink"]` in `web/src/dashboard/primitives/table/table.tsx`
 * without modifying the Table primitive.
 */
export function createTableRowDrillDown<Row>(options: {
  readonly link: ItemLink;
  readonly label: (row: Row) => string;
  readonly contextForRow: (row: Row) => DrillDownContext;
  readonly onNavigate: (resolved: ResolvedDrillDown, row: Row) => void;
}): { readonly label: (row: Row) => string; readonly open: (row: Row) => void } {
  return {
    label: options.label,
    open: (row: Row) => {
      const resolved = resolveDrillDown(options.link, options.contextForRow(row));
      if (resolved) options.onNavigate(resolved, row);
    },
  };
}

/**
 * Adapter that fits `EntityListProps["authorizedEntityHref"]` in
 * `web/src/dashboard/primitives/entity_list/entity-list.tsx` without modifying EntityList.
 */
export function createEntityListHrefResolver(options: {
  readonly link: EntityTimelineItemLink;
  readonly baseContext: Omit<DrillDownContext, "entity">;
  readonly isAuthorized?: ((entity: EntityRef, id: string) => boolean) | undefined;
}): (entity: EntityRef, id: string) => string | null {
  return (entity, id) => {
    if (options.isAuthorized && !options.isAuthorized(entity, id)) return null;
    const resolved = resolveDrillDown(options.link, {
      ...options.baseContext,
      entity: { kind: entity, id },
    });
    return resolved ? resolved.href : null;
  };
}
