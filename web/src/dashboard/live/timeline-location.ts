import * as v from "valibot";
import { I64_MAX } from "../../api/wire.ts";
import { parseSignedInstant } from "../../logs/time.ts";
import type { EntitiesResult, ReadWindow } from "../../api/dashboard.ts";
import {
  isEventTypeId, isFieldId, isRelativeDuration, querySourceEventIds,
  type EntitiesQuery, type EntityRef, type EntityTimelineQuery, type EventTypeId, type FieldId, type TimeRangeSpec,
} from "../controls/query-ir.ts";
import {
  isValidEntityKind, isValidEntityValue, resolveDrillDown,
  type DrillDownFilter, type DrillDownProject, type EntityTimelineItemLink,
} from "../inspect/drill-down.ts";

const Comparison = v.picklist(["eq", "ne", "gt", "gte", "lt", "lte"]);
const TextField = v.picklist(["env", "service", "release"]);
const Severity = v.pipe(v.number(), v.integer(), v.minValue(0), v.maxValue(255));
const Exists = v.exactOptional(v.nullable(v.boolean()));
const Field = v.custom<FieldId>((value) => typeof value === "string" && isFieldId(value));
const Numeric = v.pipe(v.number(), v.finite());
const Scalar = v.union([v.string(), Numeric, v.boolean()]);
function values<T extends v.GenericSchema>(item: T) {
  return v.pipe(v.array(item), v.minLength(1), v.maxLength(64));
}
const ProjectFilter = v.union([
  v.strictObject({ field: TextField, op: v.union([Comparison, v.literal("contains")]), value: v.string() }),
  v.strictObject({ field: TextField, op: v.literal("in"), value: values(v.string()) }),
  v.strictObject({ field: TextField, op: v.literal("exists"), value: Exists }),
  v.strictObject({ field: v.literal("severity"), op: Comparison, value: Severity }),
  v.strictObject({ field: v.literal("severity"), op: v.literal("in"), value: values(Severity) }),
  v.strictObject({ field: v.literal("severity"), op: v.literal("exists"), value: Exists }),
]);
const EventFilter = v.union([
  ProjectFilter,
  v.strictObject({ field: Field, op: v.picklist(["eq", "ne"]), value: Scalar }),
  v.strictObject({ field: Field, op: v.picklist(["gt", "gte", "lt", "lte"]), value: v.union([Numeric, v.string()]) }),
  v.strictObject({ field: Field, op: v.literal("contains"), value: v.string() }),
  v.strictObject({ field: Field, op: v.literal("in"), value: values(Scalar) }),
  v.strictObject({ field: Field, op: v.literal("exists"), value: Exists }),
]);
const ProjectFilters = v.pipe(v.array(ProjectFilter), v.maxLength(32));
const EventFilters = v.pipe(v.array(EventFilter), v.maxLength(32));

function validNs(text: string): boolean {
  if (!/^(?:0|-?[1-9]\d{0,18})$/.test(text)) return false;
  const number = BigInt(text);
  return number >= -I64_MAX - 1n && number <= I64_MAX;
}

function parseTime(params: URLSearchParams): TimeRangeSpec | null {
  const names = ["range", "from", "until", "from_ns", "until_ns"];
  const supplied = names.filter((name) => params.has(name));
  if (!supplied.length) return { range: "24h" };
  if (supplied.some((name) => params.getAll(name).length !== 1)) return null;
  const range = params.get("range");
  if (supplied.length === 1 && range !== null && isRelativeDuration(range)) return { range };
  if (supplied.length !== 2) return null;
  const fromNs = params.get("from_ns");
  const untilNs = params.get("until_ns");
  if (fromNs !== null && untilNs !== null && validNs(fromNs) && validNs(untilNs) && BigInt(fromNs) < BigInt(untilNs)) {
    return { from_ns: fromNs, until_ns: untilNs };
  }
  const from = params.get("from");
  const until = params.get("until");
  if (from === null || until === null) return null;
  const start = parseSignedInstant(from);
  const end = parseSignedInstant(until);
  return start !== null && end !== null && start < end ? { from, until } : null;
}

// The inspector's older f parameter uses text operands. Ranked links use JSON
// so registry string, numeric and boolean operands retain their types.
function legacyPredicates(entries: readonly string[]): unknown[] {
  const predicates: unknown[] = [];
  const lists = new Map<string, (string | number)[]>();
  for (const entry of entries) {
    const match = /^([^:]+):([^:]+):([\s\S]*)$/.exec(entry);
    if (!match) return [null];
    const [, field, op, text] = match;
    if (field === undefined || op === undefined || text === undefined) return [null];
    if (op === "exists") {
      predicates.push({ field, op, value: text === "true" ? true : text === "false" ? false : text });
    } else {
      const value = field === "severity" && /^\d+$/.test(text) ? Number(text) : text;
      if (op === "in") {
        const items = lists.get(field) ?? [];
        items.push(value);
        lists.set(field, items);
      } else {
        predicates.push({ field, op, value });
      }
    }
  }
  return [...predicates, ...[...lists].map(([field, value]) => ({ field, op: "in", value }))];
}

export function parseTimelineLocation(entity: string, id: string, search: string): EntityTimelineQuery | null {
  if (!isValidEntityKind(entity) || !isValidEntityValue(id)) return null;
  const params = new URLSearchParams(search);
  const time = parseTime(params);
  if (!time) return null;
  const events = params.getAll("event").filter(isEventTypeId);
  if (events.length !== params.getAll("event").length || events.length > 32 || new Set(events).size !== events.length) return null;
  const encoded = params.getAll("predicates");
  const legacy = params.getAll("f");
  if (encoded.length > 1 || (encoded.length && legacy.length)) return null;
  let filters: unknown = legacyPredicates(legacy);
  if (encoded[0] !== undefined) {
    try { filters = JSON.parse(encoded[0]); } catch { return null; }
  }
  const base = { kind: "entity_timeline", entity, entity_value: id, time, order: "desc" } as const;
  if (events.length) {
    const checked = v.safeParse(EventFilters, filters);
    return checked.success ? { ...base, source: { events }, filters: checked.output } : null;
  }
  const checked = v.safeParse(ProjectFilters, filters);
  return checked.success ? { ...base, source: { scope: "project" }, filters: checked.output } : null;
}

export function rankedEntityHref(project: DrillDownProject, link: EntityTimelineItemLink,
  query: EntitiesQuery, result: EntitiesResult, entity: EntityRef, id: string): string | null {
  if (entity !== query.entity || (link.entity && link.entity !== entity)
    || !result.rows.some((row) => row.entity_value === id)) return null;
  const sources = new Set(link.filters_from ?? ["time", "scope"]);
  const predicates = query.filters?.filter((filter) => sources.has("filters")
    || (sources.has("scope") && ["env", "service", "release"].includes(filter.field))) ?? [];
  return scopedTimelineHref(project, entity, id, querySourceEventIds(query), predicates,
    sources.has("time") ? result.window : undefined);
}

export function scopedTimelineHref(project: DrillDownProject, entity: EntityRef, id: string,
  events: readonly EventTypeId[], predicates: readonly DrillDownFilter[], window?: ReadWindow): string | null {
  const target = resolveDrillDown({ to: "entity_timeline", filters_from: ["entity"] }, { project, entity: { kind: entity, id } });
  if (!target) return null;
  const params = new URLSearchParams();
  for (const event of events) params.append("event", event);
  if (window) {
    params.set("from_ns", window.from_ns);
    params.set("until_ns", window.until_ns);
  }
  if (predicates.length) params.set("predicates", JSON.stringify(predicates));
  const search = params.toString();
  if (!parseTimelineLocation(entity, id, search)) return null;
  return search ? target.href + "?" + search : target.href;
}
