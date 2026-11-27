import * as v from "valibot";
import {
  BUILTIN_GROUP_BY_DIMENSIONS,
  EVENT_TYPE_ID_RE,
  FIELD_ID_RE,
  ITEM_ID_RE,
  RELATIVE_DURATION_RE,
  isBuiltinGroupByDimension,
  isEventTypeId,
  isFieldId,
  isProjectSource,
  isRelativeDuration,
  querySourceEventIds,
  type DisplayPrimitive,
  type EventTypeId,
  type FieldId,
  type QueryIr,
} from "../controls/index.ts";
import { DISPLAY_PRIMITIVES } from "../inspect/index.ts";
import {
  ALERT_RULE_ID_RE,
  ALLOWED_QUERY_KINDS_BY_PRIMITIVE,
  ENTITY_ID_RE,
  MAX_LAYOUT_H,
  MAX_LAYOUT_W,
  MEASURE_NAME_RE,
  MIN_LAYOUT_H,
  MIN_LAYOUT_W,
  NUMERIC_AGGREGATIONS,
  PAGE_ICONS,
  PAGE_ID_RE,
  SECTION_ID_RE,
  SPEC_VERSION,
  USER_MODIFIED_PATH_RE,
  findCatalogField,
  isNumericFieldType,
  type BuilderRegistryCatalog,
  type DashboardSnapshot,
  type ItemSpec,
  type PageSpec,
  type SectionSpec,
} from "./spec.ts";

export type ValidationIssue = {
  readonly path: string;
  readonly message: string;
};

export type ValidationResult<T> =
  | { readonly ok: true; readonly value: T }
  | { readonly ok: false; readonly issues: readonly ValidationIssue[] };

const VALUE_FORMATS = new Set(["number", "currency_usd", "percent", "duration_ms", "bytes"]);
const ANNOTATION_SOURCES = new Set(["deploys", "alerts", "parser_changes"]);
const PERCENTILE_NAMES = new Set(["p25", "p50", "p75", "p90", "p95", "p99"]);
const RETENTION_PERIODS = new Set(["hour", "day", "week", "month"]);
const SCALE_TYPES = new Set(["linear", "log"]);
const LOG_COLUMNS = new Set(["ts", "severity", "service", "env", "release", "event", "body"]);
const ALERT_STATES = new Set(["open", "pending", "firing", "acknowledged", "resolved"]);
const LINK_FILTER_SOURCES = new Set(["time", "group", "entity", "scope", "filters"]);
const OWNERSHIP_ORIGINS = new Set(["agent", "user", "system"]);
const PROVENANCE_CREATORS = new Set(["dashboard-agent", "chat", "user", "system"]);

const ALLOWED_CONFIG_KEYS: Readonly<Record<DisplayPrimitive, ReadonlySet<string>>> = {
  metric_tile: new Set(["format", "compare", "good_direction", "sparkline"]),
  timeseries: new Set(["style", "stack", "y_format", "annotations"]),
  bar: new Set(["orientation", "limit", "other_bucket", "format", "show_share"]),
  funnel: new Set(["window", "breakdown"]),
  retention: new Set(["period", "periods_shown"]),
  distribution: new Set(["buckets", "percentiles", "scale", "format"]),
  heatmap: new Set(["x", "y", "scale", "format"]),
  table: new Set(["columns", "sort", "row_link"]),
  log_stream: new Set(["columns", "live", "wrap"]),
  entity_list: new Set(["entity", "columns", "row_link"]),
  entity_timeline: new Set(["entity", "event_types"]),
  alert_list: new Set(["rules", "states"]),
  note: new Set(["text", "bindings"]),
};

const ALLOWED_ITEM_KEYS = new Set([
  "spec_version",
  "id",
  "primitive",
  "title",
  "description",
  "query",
  "config",
  "link",
  "layout",
  "ownership",
  "provenance",
]);

const ALLOWED_LAYOUT_KEYS = new Set(["w", "h"]);
const ALLOWED_OWNERSHIP_KEYS = new Set(["origin", "pinned", "user_modified"]);
const ALLOWED_PROVENANCE_KEYS = new Set(["created_by", "run", "thread", "reason", "archetype"]);
const ALLOWED_PAGE_KEYS = new Set([
  "id",
  "title",
  "icon",
  "order",
  "filter_bar",
  "sections",
  "ownership",
]);
const ALLOWED_SECTION_KEYS = new Set(["id", "title", "items"]);

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isPositiveInt(value: unknown, min: number, max: number): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= min && value <= max;
}

function isEntityRef(value: unknown): boolean {
  return value === "actor" || value === "account" || (typeof value === "string" && ENTITY_ID_RE.test(value));
}

function isEventGroupByDimension(value: unknown): boolean {
  return typeof value === "string" && (isFieldId(value) || isBuiltinGroupByDimension(value));
}

function checkClosedKeys(
  obj: Record<string, unknown>,
  allowed: ReadonlySet<string>,
  prefix: string,
  issues: ValidationIssue[],
): void {
  for (const key of Object.keys(obj)) {
    if (!allowed.has(key)) {
      issues.push({
        path: prefix ? `${prefix}.${key}` : key,
        message: `Unknown property "${key}" is not allowed.`,
      });
    }
  }
}

export function noteTextHasLiteralDigits(text: string): boolean {
  // Strip valid markdown links [label](url) (still checking label) and {{binding}} tokens.
  const pattern = /\[([^\]\n]+)\]\(([^)\n]+)\)|\{\{([a-z][a-z0-9_]{0,63})\}\}/g;
  let cursor = 0;
  for (const match of text.matchAll(pattern)) {
    const index = match.index ?? 0;
    const before = text.slice(cursor, index);
    if (/\p{N}/u.test(before)) return true;
    const label = match[1];
    if (label !== undefined && /\p{N}/u.test(label)) return true;
    cursor = index + match[0].length;
  }
  const tail = text.slice(cursor);
  return /\p{N}/u.test(tail);
}

function validateOwnership(value: unknown, prefix: string, issues: ValidationIssue[]): void {
  if (!isRecord(value)) {
    issues.push({ path: prefix, message: "Ownership must be an object." });
    return;
  }
  checkClosedKeys(value, ALLOWED_OWNERSHIP_KEYS, prefix, issues);
  if (typeof value.origin !== "string" || !OWNERSHIP_ORIGINS.has(value.origin)) {
    issues.push({ path: `${prefix}.origin`, message: "Origin must be agent, user, or system." });
  }
  if (typeof value.pinned !== "boolean") {
    issues.push({ path: `${prefix}.pinned`, message: "Pinned must be a boolean." });
  }
  if (!Array.isArray(value.user_modified)) {
    issues.push({ path: `${prefix}.user_modified`, message: "user_modified must be an array." });
  } else {
    const seen = new Set<string>();
    for (let i = 0; i < value.user_modified.length; i++) {
      const entry = value.user_modified[i];
      if (typeof entry !== "string" || !USER_MODIFIED_PATH_RE.test(entry) || entry.length > 128) {
        issues.push({
          path: `${prefix}.user_modified[${i}]`,
          message: "Modified path must be dot-separated snake_case.",
        });
      } else if (seen.has(entry)) {
        issues.push({
          path: `${prefix}.user_modified[${i}]`,
          message: `Duplicate modified path "${entry}".`,
        });
      } else {
        seen.add(entry);
      }
    }
  }
}

function validateLayout(value: unknown, prefix: string, issues: ValidationIssue[]): void {
  if (!isRecord(value)) {
    issues.push({ path: prefix, message: "Layout must be an object with w and h." });
    return;
  }
  for (const key of Object.keys(value)) {
    if (!ALLOWED_LAYOUT_KEYS.has(key)) {
      issues.push({
        path: `${prefix}.${key}`,
        message: `Layout persists only 12-column grid sizes (w, h); "${key}" is forbidden.`,
      });
    }
  }
  if (!isPositiveInt(value.w, MIN_LAYOUT_W, MAX_LAYOUT_W)) {
    issues.push({
      path: `${prefix}.w`,
      message: `Width must be an integer between ${MIN_LAYOUT_W} and ${MAX_LAYOUT_W} columns.`,
    });
  }
  if (!isPositiveInt(value.h, MIN_LAYOUT_H, MAX_LAYOUT_H)) {
    issues.push({
      path: `${prefix}.h`,
      message: `Height must be an integer between ${MIN_LAYOUT_H} and ${MAX_LAYOUT_H} rows.`,
    });
  }
}

function validateLink(
  value: unknown,
  prefix: string,
  issues: ValidationIssue[],
  pageIds?: ReadonlySet<string>,
): void {
  if (!isRecord(value)) {
    issues.push({ path: prefix, message: "Link must be an object." });
    return;
  }
  if (value.to !== "logs" && value.to !== "entity_timeline" && value.to !== "page") {
    issues.push({ path: `${prefix}.to`, message: "Link target must be logs, entity_timeline, or page." });
    return;
  }
  const allowed =
    value.to === "logs"
      ? new Set(["to", "filters_from"])
      : value.to === "entity_timeline"
        ? new Set(["to", "entity", "filters_from"])
        : new Set(["to", "page", "filters_from"]);
  checkClosedKeys(value, allowed, prefix, issues);

  if (value.to === "page") {
    if (typeof value.page !== "string" || !PAGE_ID_RE.test(value.page)) {
      issues.push({ path: `${prefix}.page`, message: "Page link must reference a valid pg_ page ID." });
    } else if (pageIds && !pageIds.has(value.page)) {
      issues.push({ path: `${prefix}.page`, message: `Referenced page "${value.page}" does not exist.` });
    }
  }
  if (value.to === "entity_timeline" && value.entity !== undefined && !isEntityRef(value.entity)) {
    issues.push({ path: `${prefix}.entity`, message: "Entity link target must be actor, account, or ent_ ID." });
  }
  if (value.filters_from !== undefined) {
    if (!Array.isArray(value.filters_from) || value.filters_from.length === 0) {
      issues.push({ path: `${prefix}.filters_from`, message: "filters_from must be a non-empty array." });
    } else {
      for (let i = 0; i < value.filters_from.length; i++) {
        const entry = value.filters_from[i];
        if (typeof entry !== "string" || !LINK_FILTER_SOURCES.has(entry)) {
          issues.push({
            path: `${prefix}.filters_from[${i}]`,
            message: "Invalid link filter source.",
          });
        }
      }
    }
  }
}

function validateConfig(
  primitive: DisplayPrimitive,
  config: unknown,
  prefix: string,
  issues: ValidationIssue[],
  catalog?: BuilderRegistryCatalog,
  pageIds?: ReadonlySet<string>,
): void {
  if (!isRecord(config)) {
    issues.push({ path: prefix, message: "Config must be an object." });
    return;
  }
  checkClosedKeys(config, ALLOWED_CONFIG_KEYS[primitive], prefix, issues);

  switch (primitive) {
    case "metric_tile": {
      if (config.format !== undefined && (typeof config.format !== "string" || !VALUE_FORMATS.has(config.format))) {
        issues.push({ path: `${prefix}.format`, message: "Invalid number format." });
      }
      if (config.compare !== undefined && config.compare !== "none" && config.compare !== "previous_period") {
        issues.push({ path: `${prefix}.compare`, message: "Compare must be none or previous_period." });
      }
      if (
        config.good_direction !== undefined &&
        config.good_direction !== "up" &&
        config.good_direction !== "down" &&
        config.good_direction !== "neutral"
      ) {
        issues.push({ path: `${prefix}.good_direction`, message: "Good direction must be up, down, or neutral." });
      }
      if (config.sparkline !== undefined && typeof config.sparkline !== "boolean") {
        issues.push({ path: `${prefix}.sparkline`, message: "sparkline must be a boolean." });
      }
      break;
    }
    case "timeseries": {
      if (config.style !== undefined && config.style !== "line" && config.style !== "area" && config.style !== "bar") {
        issues.push({ path: `${prefix}.style`, message: "Style must be line, area, or bar." });
      }
      if (config.stack !== undefined && typeof config.stack !== "boolean") {
        issues.push({ path: `${prefix}.stack`, message: "stack must be a boolean." });
      }
      if (config.y_format !== undefined && (typeof config.y_format !== "string" || !VALUE_FORMATS.has(config.y_format))) {
        issues.push({ path: `${prefix}.y_format`, message: "Invalid Y-axis format." });
      }
      if (config.annotations !== undefined) {
        if (!Array.isArray(config.annotations)) {
          issues.push({ path: `${prefix}.annotations`, message: "Annotations must be an array." });
        } else {
          for (let i = 0; i < config.annotations.length; i++) {
            const entry = config.annotations[i];
            if (typeof entry !== "string" || !ANNOTATION_SOURCES.has(entry)) {
              issues.push({ path: `${prefix}.annotations[${i}]`, message: "Invalid annotation source." });
            }
          }
        }
      }
      break;
    }
    case "bar": {
      if (
        config.orientation !== undefined &&
        config.orientation !== "horizontal" &&
        config.orientation !== "vertical"
      ) {
        issues.push({ path: `${prefix}.orientation`, message: "Orientation must be horizontal or vertical." });
      }
      if (config.limit !== undefined && !isPositiveInt(config.limit, 1, 50)) {
        issues.push({ path: `${prefix}.limit`, message: "Bar limit must be an integer from 1 to 50." });
      }
      if (config.other_bucket !== undefined && typeof config.other_bucket !== "boolean") {
        issues.push({ path: `${prefix}.other_bucket`, message: "other_bucket must be a boolean." });
      }
      if (config.format !== undefined && (typeof config.format !== "string" || !VALUE_FORMATS.has(config.format))) {
        issues.push({ path: `${prefix}.format`, message: "Invalid bar value format." });
      }
      if (config.show_share !== undefined && typeof config.show_share !== "boolean") {
        issues.push({ path: `${prefix}.show_share`, message: "show_share must be a boolean." });
      }
      break;
    }
    case "funnel": {
      if (config.window !== undefined && (typeof config.window !== "string" || !isRelativeDuration(config.window))) {
        issues.push({ path: `${prefix}.window`, message: "Window must be a relative duration like 1h or 7d." });
      }
      if (config.breakdown !== undefined && !isEventGroupByDimension(config.breakdown)) {
        issues.push({ path: `${prefix}.breakdown`, message: "Invalid funnel breakdown dimension." });
      }
      break;
    }
    case "retention": {
      if (config.period !== undefined && (typeof config.period !== "string" || !RETENTION_PERIODS.has(config.period))) {
        issues.push({ path: `${prefix}.period`, message: "Period must be hour, day, week, or month." });
      }
      if (config.periods_shown !== undefined && !isPositiveInt(config.periods_shown, 1, 52)) {
        issues.push({ path: `${prefix}.periods_shown`, message: "periods_shown must be an integer from 1 to 52." });
      }
      break;
    }
    case "distribution": {
      if (config.buckets !== undefined && !isPositiveInt(config.buckets, 2, 200)) {
        issues.push({ path: `${prefix}.buckets`, message: "Buckets must be an integer from 2 to 200." });
      }
      if (config.percentiles !== undefined) {
        if (!Array.isArray(config.percentiles) || config.percentiles.length === 0 || config.percentiles.length > 6) {
          issues.push({ path: `${prefix}.percentiles`, message: "Select between 1 and 6 percentiles." });
        } else {
          for (let i = 0; i < config.percentiles.length; i++) {
            const p = config.percentiles[i];
            if (typeof p !== "string" || !PERCENTILE_NAMES.has(p)) {
              issues.push({ path: `${prefix}.percentiles[${i}]`, message: "Invalid percentile." });
            }
          }
        }
      }
      if (config.scale !== undefined && (typeof config.scale !== "string" || !SCALE_TYPES.has(config.scale))) {
        issues.push({ path: `${prefix}.scale`, message: "Scale must be linear or log." });
      }
      if (config.format !== undefined && (typeof config.format !== "string" || !VALUE_FORMATS.has(config.format))) {
        issues.push({ path: `${prefix}.format`, message: "Invalid value format." });
      }
      break;
    }
    case "heatmap": {
      if (!isEventGroupByDimension(config.x)) {
        issues.push({ path: `${prefix}.x`, message: "Heatmap requires a valid X dimension." });
      }
      if (!isEventGroupByDimension(config.y)) {
        issues.push({ path: `${prefix}.y`, message: "Heatmap requires a valid Y dimension." });
      }
      if (config.scale !== undefined && (typeof config.scale !== "string" || !SCALE_TYPES.has(config.scale))) {
        issues.push({ path: `${prefix}.scale`, message: "Scale must be linear or log." });
      }
      if (config.format !== undefined && (typeof config.format !== "string" || !VALUE_FORMATS.has(config.format))) {
        issues.push({ path: `${prefix}.format`, message: "Invalid value format." });
      }
      break;
    }
    case "table": {
      if (!Array.isArray(config.columns) || config.columns.length === 0 || config.columns.length > 32) {
        issues.push({ path: `${prefix}.columns`, message: "Table requires between 1 and 32 columns." });
      } else {
        for (let i = 0; i < config.columns.length; i++) {
          const col = config.columns[i];
          if (!isRecord(col) || typeof col.key !== "string" || col.key.trim().length === 0) {
            issues.push({ path: `${prefix}.columns[${i}].key`, message: "Column key is required." });
          } else {
            checkClosedKeys(col, new Set(["key", "label", "format"]), `${prefix}.columns[${i}]`, issues);
            if (col.format !== undefined && (typeof col.format !== "string" || !VALUE_FORMATS.has(col.format))) {
              issues.push({ path: `${prefix}.columns[${i}].format`, message: "Invalid column format." });
            }
          }
        }
      }
      if (config.sort !== undefined) {
        if (
          !isRecord(config.sort) ||
          typeof config.sort.column !== "string" ||
          (config.sort.direction !== "asc" && config.sort.direction !== "desc")
        ) {
          issues.push({ path: `${prefix}.sort`, message: "Sort requires a column and direction (asc/desc)." });
        }
      }
      if (config.row_link !== undefined) {
        validateLink(config.row_link, `${prefix}.row_link`, issues, pageIds);
      }
      break;
    }
    case "log_stream": {
      if (config.columns !== undefined) {
        if (!Array.isArray(config.columns) || config.columns.length === 0 || config.columns.length > 7) {
          issues.push({ path: `${prefix}.columns`, message: "Select 1 to 7 log stream columns." });
        } else {
          for (let i = 0; i < config.columns.length; i++) {
            const c = config.columns[i];
            if (typeof c !== "string" || !LOG_COLUMNS.has(c)) {
              issues.push({ path: `${prefix}.columns[${i}]`, message: "Invalid log stream column." });
            }
          }
        }
      }
      if (config.live !== undefined && typeof config.live !== "boolean") {
        issues.push({ path: `${prefix}.live`, message: "live must be a boolean." });
      }
      if (config.wrap !== undefined && typeof config.wrap !== "boolean") {
        issues.push({ path: `${prefix}.wrap`, message: "wrap must be a boolean." });
      }
      break;
    }
    case "entity_list": {
      if (!isEntityRef(config.entity)) {
        issues.push({ path: `${prefix}.entity`, message: "Entity list requires actor, account, or an ent_ ID." });
      }
      if (!Array.isArray(config.columns) || config.columns.length === 0 || config.columns.length > 16) {
        issues.push({ path: `${prefix}.columns`, message: "Entity list requires between 1 and 16 columns." });
      }
      if (config.row_link !== undefined) {
        validateLink(config.row_link, `${prefix}.row_link`, issues, pageIds);
      }
      break;
    }
    case "entity_timeline": {
      if (!isEntityRef(config.entity)) {
        issues.push({ path: `${prefix}.entity`, message: "Entity timeline requires actor, account, or an ent_ ID." });
      }
      if (config.event_types !== undefined) {
        if (!Array.isArray(config.event_types) || config.event_types.length === 0) {
          issues.push({ path: `${prefix}.event_types`, message: "event_types must be non-empty when set." });
        } else {
          for (let i = 0; i < config.event_types.length; i++) {
            const eventId = config.event_types[i];
            if (typeof eventId !== "string" || !isEventTypeId(eventId)) {
              issues.push({ path: `${prefix}.event_types[${i}]`, message: "Invalid event type ID." });
            }
          }
        }
      }
      break;
    }
    case "alert_list": {
      if (config.rules !== undefined) {
        if (!Array.isArray(config.rules) || config.rules.length === 0) {
          issues.push({ path: `${prefix}.rules`, message: "Rules must be non-empty when set." });
        } else {
          for (let i = 0; i < config.rules.length; i++) {
            const ruleId = config.rules[i];
            if (typeof ruleId !== "string" || !ALERT_RULE_ID_RE.test(ruleId)) {
              issues.push({ path: `${prefix}.rules[${i}]`, message: "Invalid alert rule ID (expected alr_...)." });
            } else if (catalog) {
              const found = catalog.alertRules.find((r) => r.id === ruleId);
              if (!found) {
                issues.push({ path: `${prefix}.rules[${i}]`, message: `Alert rule "${ruleId}" was not found.` });
              } else if (found.retired) {
                issues.push({ path: `${prefix}.rules[${i}]`, message: `Alert rule "${found.name}" is retired.` });
              }
            }
          }
        }
      }
      if (config.states !== undefined) {
        if (!Array.isArray(config.states) || config.states.length === 0) {
          issues.push({ path: `${prefix}.states`, message: "Select at least one incident state." });
        } else {
          for (let i = 0; i < config.states.length; i++) {
            const st = config.states[i];
            if (typeof st !== "string" || !ALERT_STATES.has(st)) {
              issues.push({ path: `${prefix}.states[${i}]`, message: "Invalid incident state." });
            }
          }
        }
      }
      break;
    }
    case "note": {
      if (typeof config.text !== "string" || config.text.trim().length === 0 || config.text.length > 2000) {
        issues.push({ path: `${prefix}.text`, message: "Note text must be between 1 and 2,000 characters." });
      } else if (noteTextHasLiteralDigits(config.text)) {
        issues.push({
          path: `${prefix}.text`,
          message: "Note text cannot embed literal numbers. Bind computed numbers via {{binding_name}}.",
        });
      }
      if (config.bindings !== undefined) {
        if (!isRecord(config.bindings)) {
          issues.push({ path: `${prefix}.bindings`, message: "Note bindings must be an object." });
        } else {
          for (const [name, binding] of Object.entries(config.bindings)) {
            if (!MEASURE_NAME_RE.test(name)) {
              issues.push({
                path: `${prefix}.bindings.${name}`,
                message: `Binding name "${name}" must be snake_case.`,
              });
            }
            if (!isRecord(binding) || !isRecord(binding.query) || binding.query.kind !== "scalar") {
              issues.push({
                path: `${prefix}.bindings.${name}.query`,
                message: "Each note binding must carry a scalar query.",
              });
            } else {
              validateQueryReferences(
                binding.query as unknown as QueryIr,
                `${prefix}.bindings.${name}.query`,
                issues,
                catalog,
              );
            }
          }
        }
      }
      break;
    }
  }
}

function validateEventRef(
  eventId: EventTypeId,
  path: string,
  issues: ValidationIssue[],
  catalog?: BuilderRegistryCatalog,
): void {
  if (!EVENT_TYPE_ID_RE.test(eventId)) {
    issues.push({ path, message: `Invalid event type ID "${eventId}".` });
    return;
  }
  if (!catalog) return;
  const found = catalog.events.find((e) => e.id === eventId);
  if (!found) {
    issues.push({ path, message: `Event type "${eventId}" does not exist in this project's registry.` });
  } else if (found.retired) {
    issues.push({ path, message: `Event type "${found.name}" (${eventId}) is retired and cannot be used.` });
  }
}

function validateFieldRef(
  fieldId: FieldId,
  path: string,
  issues: ValidationIssue[],
  catalog?: BuilderRegistryCatalog,
  allowedEventIds?: readonly EventTypeId[],
  requireNumeric?: boolean,
): void {
  if (!FIELD_ID_RE.test(fieldId)) {
    issues.push({ path, message: `Invalid field ID "${fieldId}".` });
    return;
  }
  if (!catalog) return;
  const match = findCatalogField(catalog, fieldId);
  if (!match) {
    issues.push({ path, message: `Field "${fieldId}" does not exist in this project's registry.` });
    return;
  }
  if (match.field.retired) {
    issues.push({
      path,
      message: `Field "${match.field.name}" (${fieldId}) is retired and cannot be used.`,
    });
    return;
  }
  if (allowedEventIds && allowedEventIds.length > 0 && !allowedEventIds.includes(match.event.id)) {
    issues.push({
      path,
      message: `Field "${match.field.name}" belongs to "${match.event.name}", not the selected event source.`,
    });
  }
  if (requireNumeric && !isNumericFieldType(match.field.type)) {
    issues.push({
      path,
      message: `Field "${match.field.name}" has type ${match.field.type}, but this aggregation requires a numeric field.`,
    });
  }
}

function validateQueryReferences(
  query: QueryIr,
  prefix: string,
  issues: ValidationIssue[],
  catalog?: BuilderRegistryCatalog,
): void {
  const sourceEvents = querySourceEventIds(query);
  for (let i = 0; i < sourceEvents.length; i++) {
    validateEventRef(sourceEvents[i]!, `${prefix}.source`, issues, catalog);
  }

  const projectScoped = query.kind === "logs" || isProjectSource(query.source);

  if ("measures" in query && Array.isArray(query.measures)) {
    if (query.measures.length === 0) {
      issues.push({ path: `${prefix}.measures`, message: "At least one measure is required." });
    }
    const measureNames = new Set<string>();
    for (let i = 0; i < query.measures.length; i++) {
      const measure = query.measures[i]!;
      if (!MEASURE_NAME_RE.test(measure.name)) {
        issues.push({
          path: `${prefix}.measures[${i}].name`,
          message: `Measure name "${measure.name}" must be snake_case.`,
        });
      }
      if (measureNames.has(measure.name)) {
        issues.push({
          path: `${prefix}.measures[${i}].name`,
          message: `Duplicate measure name "${measure.name}".`,
        });
      }
      measureNames.add(measure.name);
      if ("agg" in measure) {
        const needsNumeric = NUMERIC_AGGREGATIONS.has(measure.agg);
        if (needsNumeric && !measure.field) {
          issues.push({
            path: `${prefix}.measures[${i}].field`,
            message: `Aggregation "${measure.agg}" requires a numeric field.`,
          });
        }
        if (measure.field && isFieldId(measure.field)) {
          if (projectScoped) {
            issues.push({
              path: `${prefix}.measures[${i}].field`,
              message: "Field IDs cannot be used with a project-scoped source.",
            });
          } else {
            validateFieldRef(
              measure.field,
              `${prefix}.measures[${i}].field`,
              issues,
              catalog,
              sourceEvents,
              needsNumeric,
            );
          }
        }
      }
    }
  }

  if ("group_by" in query && Array.isArray(query.group_by)) {
    for (let i = 0; i < query.group_by.length; i++) {
      const dim = query.group_by[i]!;
      if (isFieldId(dim)) {
        if (projectScoped) {
          issues.push({
            path: `${prefix}.group_by[${i}]`,
            message: "Field IDs in group_by require an event source.",
          });
        } else {
          validateFieldRef(dim, `${prefix}.group_by[${i}]`, issues, catalog, sourceEvents, false);
        }
      } else if (!isBuiltinGroupByDimension(dim)) {
        issues.push({
          path: `${prefix}.group_by[${i}]`,
          message: `Invalid group_by dimension "${String(dim)}". Expected a field ID or one of ${BUILTIN_GROUP_BY_DIMENSIONS.join(", ")}.`,
        });
      }
    }
  }

  if (query.kind === "distribution") {
    validateFieldRef(query.field, `${prefix}.field`, issues, catalog, sourceEvents, true);
  }

  if (query.kind === "funnel") {
    if (query.steps.length < 2) {
      issues.push({ path: `${prefix}.steps`, message: "A funnel requires at least 2 ordered steps." });
    }
    if (!RELATIVE_DURATION_RE.test(query.window)) {
      issues.push({ path: `${prefix}.window`, message: "Funnel window must be a relative duration like 1h." });
    }
    for (let i = 0; i < query.steps.length; i++) {
      validateEventRef(query.steps[i]!.event, `${prefix}.steps[${i}].event`, issues, catalog);
    }
  }

  if (query.kind === "retention") {
    validateEventRef(query.cohort.event, `${prefix}.cohort.event`, issues, catalog);
    if (query.return?.event) {
      validateEventRef(query.return.event, `${prefix}.return.event`, issues, catalog);
    }
    if (query.return?.events) {
      for (let i = 0; i < query.return.events.length; i++) {
        validateEventRef(query.return.events[i]!, `${prefix}.return.events[${i}]`, issues, catalog);
      }
    }
  }

  if (query.kind === "rows") {
    if (query.fields.length === 0) {
      issues.push({ path: `${prefix}.fields`, message: "Rows query requires at least one field." });
    }
    for (let i = 0; i < query.fields.length; i++) {
      const col = query.fields[i]!;
      if (isFieldId(col)) {
        validateFieldRef(col, `${prefix}.fields[${i}]`, issues, catalog, sourceEvents, false);
      }
    }
  }

  if ("entity" in query && query.entity !== undefined && catalog) {
    const ent = catalog.entities.find((e) => e.ref === query.entity);
    if (ent?.retired) {
      issues.push({ path: `${prefix}.entity`, message: `Entity "${ent.label}" is retired.` });
    }
  }
}

export function validateItemSpec(
  raw: unknown,
  options?: {
    readonly catalog?: BuilderRegistryCatalog | undefined;
    readonly pageIds?: ReadonlySet<string> | undefined;
    readonly pathPrefix?: string | undefined;
  },
): ValidationResult<ItemSpec> {
  const issues: ValidationIssue[] = [];
  const prefix = options?.pathPrefix ?? "";
  const p = (field: string) => (prefix ? `${prefix}.${field}` : field);

  if (!isRecord(raw)) {
    return { ok: false, issues: [{ path: prefix || "item", message: "Item spec must be an object." }] };
  }

  checkClosedKeys(raw, ALLOWED_ITEM_KEYS, prefix, issues);

  if (raw.spec_version !== undefined && raw.spec_version !== SPEC_VERSION) {
    issues.push({ path: p("spec_version"), message: `Unsupported spec_version "${String(raw.spec_version)}".` });
  }

  if (typeof raw.id !== "string" || !ITEM_ID_RE.test(raw.id)) {
    issues.push({ path: p("id"), message: "Item ID must match itm_<alphanumeric>." });
  }

  if (
    typeof raw.primitive !== "string" ||
    !(DISPLAY_PRIMITIVES as readonly string[]).includes(raw.primitive)
  ) {
    issues.push({
      path: p("primitive"),
      message: "Primitive must be one of the 13 closed display primitives.",
    });
    return { ok: false, issues };
  }
  const primitive = raw.primitive as DisplayPrimitive;

  if (typeof raw.title !== "string" || raw.title.trim().length === 0 || raw.title.length > 160) {
    issues.push({ path: p("title"), message: "Title is required and must be 1–160 characters." });
  }

  if (raw.description !== undefined) {
    if (typeof raw.description !== "string" || raw.description.trim().length === 0 || raw.description.length > 500) {
      issues.push({ path: p("description"), message: "Description must be 1–500 characters when present." });
    }
  }

  const allowedKinds = ALLOWED_QUERY_KINDS_BY_PRIMITIVE[primitive];
  if (allowedKinds.length === 0) {
    if (raw.query !== undefined) {
      issues.push({
        path: p("query"),
        message: `Primitive "${primitive}" must not carry a top-level query.`,
      });
    }
  } else {
    if (!isRecord(raw.query) || typeof raw.query.kind !== "string") {
      issues.push({
        path: p("query"),
        message: `Primitive "${primitive}" requires a query of kind: ${allowedKinds.join(" or ")}.`,
      });
    } else if (!(allowedKinds as readonly string[]).includes(raw.query.kind)) {
      issues.push({
        path: p("query.kind"),
        message: `Primitive "${primitive}" cannot use query kind "${raw.query.kind}" (expected ${allowedKinds.join(" or ")}).`,
      });
    } else {
      const q = raw.query as unknown as QueryIr;
      if (primitive === "bar" && q.kind === "breakdown" && q.group_by.length !== 1) {
        issues.push({
          path: p("query.group_by"),
          message: "Bar chart requires exactly 1 group_by dimension.",
        });
      }
      if (primitive === "heatmap" && q.kind === "breakdown" && q.group_by.length !== 2) {
        issues.push({
          path: p("query.group_by"),
          message: "Heatmap requires exactly 2 group_by dimensions.",
        });
      }
      validateQueryReferences(q, p("query"), issues, options?.catalog);
    }
  }

  validateConfig(primitive, raw.config, p("config"), issues, options?.catalog, options?.pageIds);

  if (raw.link !== undefined) {
    validateLink(raw.link, p("link"), issues, options?.pageIds);
  }

  validateLayout(raw.layout, p("layout"), issues);
  validateOwnership(raw.ownership, p("ownership"), issues);

  if (raw.provenance !== undefined) {
    if (!isRecord(raw.provenance)) {
      issues.push({ path: p("provenance"), message: "Provenance must be an object." });
    } else {
      checkClosedKeys(raw.provenance, ALLOWED_PROVENANCE_KEYS, p("provenance"), issues);
      if (typeof raw.provenance.created_by !== "string" || !PROVENANCE_CREATORS.has(raw.provenance.created_by)) {
        issues.push({
          path: p("provenance.created_by"),
          message: "Provenance created_by must be dashboard-agent, chat, user, or system.",
        });
      }
    }
  }

  if (issues.length > 0) return { ok: false, issues };
  return { ok: true, value: raw as unknown as ItemSpec };
}

export function validateSectionSpec(
  raw: unknown,
  pathPrefix = "section",
): ValidationResult<SectionSpec> {
  const issues: ValidationIssue[] = [];
  const p = (field: string) => `${pathPrefix}.${field}`;

  if (!isRecord(raw)) {
    return { ok: false, issues: [{ path: pathPrefix, message: "Section must be an object." }] };
  }
  checkClosedKeys(raw, ALLOWED_SECTION_KEYS, pathPrefix, issues);

  if (typeof raw.id !== "string" || !SECTION_ID_RE.test(raw.id)) {
    issues.push({ path: p("id"), message: "Section ID must match sec_<alphanumeric>." });
  }
  if (typeof raw.title !== "string" || raw.title.trim().length === 0 || raw.title.length > 120) {
    issues.push({ path: p("title"), message: "Section title is required (1–120 characters)." });
  }
  if (!Array.isArray(raw.items)) {
    issues.push({ path: p("items"), message: "Section items must be an array of item IDs." });
  } else {
    const seen = new Set<string>();
    for (let i = 0; i < raw.items.length; i++) {
      const id = raw.items[i];
      if (typeof id !== "string" || !ITEM_ID_RE.test(id)) {
        issues.push({ path: p(`items[${i}]`), message: "Invalid item ID in section." });
      } else if (seen.has(id)) {
        issues.push({ path: p(`items[${i}]`), message: `Duplicate item "${id}" in section.` });
      } else {
        seen.add(id);
      }
    }
  }

  if (issues.length > 0) return { ok: false, issues };
  return { ok: true, value: raw as unknown as SectionSpec };
}

export function validatePageSpec(
  raw: unknown,
  options?: { readonly catalog?: BuilderRegistryCatalog | undefined; readonly pathPrefix?: string },
): ValidationResult<PageSpec> {
  const issues: ValidationIssue[] = [];
  const prefix = options?.pathPrefix ?? "page";
  const p = (field: string) => `${prefix}.${field}`;

  if (!isRecord(raw)) {
    return { ok: false, issues: [{ path: prefix, message: "Page spec must be an object." }] };
  }
  checkClosedKeys(raw, ALLOWED_PAGE_KEYS, prefix, issues);

  if (typeof raw.id !== "string" || !PAGE_ID_RE.test(raw.id)) {
    issues.push({ path: p("id"), message: "Page ID must match pg_<alphanumeric>." });
  }
  if (typeof raw.title !== "string" || raw.title.trim().length === 0 || raw.title.length > 120) {
    issues.push({ path: p("title"), message: "Page title is required (1–120 characters)." });
  }
  if (raw.icon !== undefined && (typeof raw.icon !== "string" || !(PAGE_ICONS as readonly string[]).includes(raw.icon))) {
    issues.push({ path: p("icon"), message: "Invalid page icon." });
  }
  if (typeof raw.order !== "number" || !Number.isInteger(raw.order) || raw.order < 0) {
    issues.push({ path: p("order"), message: "Page order must be a non-negative integer." });
  }

  if (!isRecord(raw.filter_bar) || !Array.isArray(raw.filter_bar.controls)) {
    issues.push({ path: p("filter_bar.controls"), message: "Page filter_bar.controls must be an array." });
  } else {
    for (let i = 0; i < raw.filter_bar.controls.length; i++) {
      const ctrl = raw.filter_bar.controls[i];
      if (!isRecord(ctrl) || typeof ctrl.primitive !== "string") {
        issues.push({ path: p(`filter_bar.controls[${i}]`), message: "Invalid filter bar control." });
        continue;
      }
      if (ctrl.primitive === "field_filter") {
        if (typeof ctrl.field !== "string" || !isFieldId(ctrl.field)) {
          issues.push({ path: p(`filter_bar.controls[${i}].field`), message: "Field filter requires a valid field ID." });
        } else if (options?.catalog) {
          validateFieldRef(ctrl.field, p(`filter_bar.controls[${i}].field`), issues, options.catalog);
        }
      } else if (
        ctrl.primitive !== "time_range" &&
        ctrl.primitive !== "scope_filter" &&
        ctrl.primitive !== "group_switch"
      ) {
        issues.push({
          path: p(`filter_bar.controls[${i}].primitive`),
          message: `Unknown filter control primitive "${ctrl.primitive}".`,
        });
      }
    }
  }

  if (!Array.isArray(raw.sections)) {
    issues.push({ path: p("sections"), message: "Page sections must be an array." });
  } else {
    const sectionIds = new Set<string>();
    for (let i = 0; i < raw.sections.length; i++) {
      const res = validateSectionSpec(raw.sections[i], p(`sections[${i}]`));
      if (!res.ok) {
        issues.push(...res.issues);
      } else if (sectionIds.has(res.value.id)) {
        issues.push({ path: p(`sections[${i}].id`), message: `Duplicate section ID "${res.value.id}".` });
      } else {
        sectionIds.add(res.value.id);
      }
    }
  }

  validateOwnership(raw.ownership, p("ownership"), issues);

  if (issues.length > 0) return { ok: false, issues };
  return { ok: true, value: raw as unknown as PageSpec };
}

export function validateDashboardSnapshot(
  raw: unknown,
  catalog?: BuilderRegistryCatalog,
): ValidationResult<DashboardSnapshot> {
  const issues: ValidationIssue[] = [];

  if (!isRecord(raw)) {
    return { ok: false, issues: [{ path: "snapshot", message: "Dashboard snapshot must be an object." }] };
  }
  checkClosedKeys(raw, new Set(["spec_version", "pages", "items"]), "", issues);

  if (raw.spec_version !== SPEC_VERSION) {
    issues.push({
      path: "spec_version",
      message: `Expected spec_version ${SPEC_VERSION}, got ${String(raw.spec_version)}.`,
    });
  }
  if (!Array.isArray(raw.pages)) {
    issues.push({ path: "pages", message: "pages must be an array." });
  }
  if (!Array.isArray(raw.items)) {
    issues.push({ path: "items", message: "items must be an array." });
  }
  if (issues.length > 0) return { ok: false, issues };

  const pagesRaw = raw.pages as unknown[];
  const itemsRaw = raw.items as unknown[];

  const pageIds = new Set<string>();
  for (let i = 0; i < pagesRaw.length; i++) {
    const page = pagesRaw[i];
    if (isRecord(page) && typeof page.id === "string") {
      if (pageIds.has(page.id)) {
        issues.push({ path: `pages[${i}].id`, message: `Duplicate page ID "${page.id}".` });
      } else {
        pageIds.add(page.id);
      }
    }
  }

  const itemIds = new Set<string>();
  for (let i = 0; i < itemsRaw.length; i++) {
    const res = validateItemSpec(itemsRaw[i], { catalog, pageIds, pathPrefix: `items[${i}]` });
    if (!res.ok) {
      issues.push(...res.issues);
    } else if (itemIds.has(res.value.id)) {
      issues.push({ path: `items[${i}].id`, message: `Duplicate item ID "${res.value.id}".` });
    } else {
      itemIds.add(res.value.id);
    }
  }

  const referencedItems = new Set<string>();
  for (let i = 0; i < pagesRaw.length; i++) {
    const res = validatePageSpec(pagesRaw[i], { catalog, pathPrefix: `pages[${i}]` });
    if (!res.ok) {
      issues.push(...res.issues);
      continue;
    }
    for (let s = 0; s < res.value.sections.length; s++) {
      const section = res.value.sections[s]!;
      for (let k = 0; k < section.items.length; k++) {
        const ref = section.items[k]!;
        if (!itemIds.has(ref)) {
          issues.push({
            path: `pages[${i}].sections[${s}].items[${k}]`,
            message: `Section "${section.title}" references missing item "${ref}".`,
          });
        } else if (referencedItems.has(ref)) {
          issues.push({
            path: `pages[${i}].sections[${s}].items[${k}]`,
            message: `Item "${ref}" is placed in more than one section.`,
          });
        } else {
          referencedItems.add(ref);
        }
      }
    }
  }

  if (issues.length > 0) return { ok: false, issues };
  return { ok: true, value: raw as unknown as DashboardSnapshot };
}

/**
 * Typed valibot schema for validating untrusted catalog data crossing the adapter boundary.
 */
const CatalogFieldSchema = v.object({
  id: v.pipe(v.string(), v.regex(FIELD_ID_RE)),
  name: v.pipe(v.string(), v.minLength(1)),
  label: v.pipe(v.string(), v.minLength(1)),
  type: v.picklist(["string", "number", "boolean", "timestamp", "money"]),
  retired: v.optional(v.boolean()),
  sampleValues: v.optional(v.array(v.union([v.string(), v.number(), v.boolean()]))),
});

const CatalogEventSchema = v.object({
  id: v.pipe(v.string(), v.regex(EVENT_TYPE_ID_RE)),
  name: v.pipe(v.string(), v.minLength(1)),
  label: v.pipe(v.string(), v.minLength(1)),
  retired: v.optional(v.boolean()),
  fields: v.array(CatalogFieldSchema),
});

const CatalogEntitySchema = v.object({
  ref: v.union([
    v.literal("actor"),
    v.literal("account"),
    v.pipe(v.string(), v.regex(ENTITY_ID_RE)),
  ]),
  label: v.pipe(v.string(), v.minLength(1)),
  retired: v.optional(v.boolean()),
});

const CatalogAlertRuleSchema = v.object({
  id: v.pipe(v.string(), v.regex(ALERT_RULE_ID_RE)),
  name: v.pipe(v.string(), v.minLength(1)),
  retired: v.optional(v.boolean()),
});

export const BuilderRegistryCatalogSchema = v.object({
  events: v.array(CatalogEventSchema),
  entities: v.array(CatalogEntitySchema),
  alertRules: v.array(CatalogAlertRuleSchema),
  scopeSuggestions: v.optional(
    v.object({
      env: v.optional(v.array(v.string())),
      service: v.optional(v.array(v.string())),
      release: v.optional(v.array(v.string())),
    }),
  ),
});

export function parseBuilderCatalog(raw: unknown): ValidationResult<BuilderRegistryCatalog> {
  const parsed = v.safeParse(BuilderRegistryCatalogSchema, raw);
  if (!parsed.success) {
    return {
      ok: false,
      issues: parsed.issues.map((issue) => ({
        path: issue.path?.map((part) => String(part.key)).join(".") || "catalog",
        message: issue.message,
      })),
    };
  }
  return { ok: true, value: parsed.output as BuilderRegistryCatalog };
}
