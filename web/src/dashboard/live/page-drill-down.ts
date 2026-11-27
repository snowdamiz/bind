import * as v from "valibot";
import type { ReadWindow } from "../../api/dashboard.ts";
import { formatInstant } from "../../logs/time.ts";
import {
  canonicalJson, isFieldId, MAX_EVENT_FILTERS, MAX_LOG_FILTERS, MAX_LOG_IN_VALUES, queryAcceptsFieldFilters,
  type EntityRef, type EventFilter, type QueryIr, type TimeRangeSpec,
} from "../controls/query-ir.ts";
import type { TimeSelection } from "../controls/types.ts";
import {
  isValidEntityKind, isValidEntityValue, resolveDrillDown,
  type DrillDownFilter, type DrillDownProject, type PageItemLink,
} from "../inspect/drill-down.ts";
import { EventFilters, parseLinkedPredicates, parseLinkedTime } from "./location-filters.ts";

export type LinkedEntity = { kind: EntityRef; id: string };
type LinkedPage = {
  kind: "linked";
  time: TimeRangeSpec | undefined;
  filters: readonly EventFilter[];
  entity: LinkedEntity | undefined;
};
export type PageDrillDown = LinkedPage | { kind: "saved" } | { kind: "invalid" };

export function parsePageDrillDown(search: string): PageDrillDown {
  const params = new URLSearchParams(search);
  const time = parseLinkedTime(params);
  const predicates = v.safeParse(EventFilters, parseLinkedPredicates(params));
  if (time === null || !predicates.success) return { kind: "invalid" };
  const kinds = params.getAll("entity_kind");
  const ids = params.getAll("entity_id");
  let entity: LinkedEntity | undefined;
  if (kinds.length || ids.length) {
    const [kind] = kinds;
    const [id] = ids;
    if (kinds.length !== 1 || ids.length !== 1 || !kind || !id
      || !isValidEntityKind(kind) || !isValidEntityValue(id)) return { kind: "invalid" };
    entity = { kind, id };
  }
  return time || predicates.output.length || entity
    ? { kind: "linked", time, filters: predicates.output, entity }
    : { kind: "saved" };
}

export function linkedPageHref(project: DrillDownProject, link: PageItemLink,
  filters: readonly DrillDownFilter[], window: ReadWindow | undefined, entity: LinkedEntity | undefined): string | null {
  const target = resolveDrillDown({ ...link, filters_from: [] }, { project });
  if (!target) return null;
  const params = new URLSearchParams();
  if (window) {
    params.set("from_ns", window.from_ns);
    params.set("until_ns", window.until_ns);
  }
  if (filters.length) params.set("predicates", JSON.stringify(filters));
  if (entity) {
    params.set("entity_kind", entity.kind);
    params.set("entity_id", entity.id);
  }
  const search = params.toString();
  if (parsePageDrillDown(search).kind === "invalid") return null;
  return search ? `${target.href}?${search}` : target.href;
}

export function linkedTimeSelection(time: TimeRangeSpec): TimeSelection {
  if ("range" in time) return { kind: "relative", range: time.range };
  if ("from" in time) return { kind: "absolute", from: time.from, until: time.until };
  return { kind: "absolute", from: formatInstant(BigInt(time.from_ns)), until: formatInstant(BigInt(time.until_ns)) };
}

type AppliedDrillDown = { query: QueryIr } | { error: string };

export function applyPageDrillDown(query: QueryIr, linked: LinkedPage, useLinkedTime: boolean): AppliedDrillDown {
  if (linked.entity && (query.kind !== "entity_timeline" || query.entity !== linked.entity.kind)) {
    return { error: "This query cannot use the linked entity." };
  }
  if (!queryAcceptsFieldFilters(query) && linked.filters.some(({ field }) => isFieldId(field))) {
    return { error: "This query cannot use the linked event field." };
  }

  const combined = new Map((query.filters ?? []).map((filter) => [canonicalJson(filter), filter]));
  for (const filter of linked.filters) combined.set(canonicalJson(filter), filter);
  const filters = [...combined.values()];
  const limit = query.kind === "logs" ? MAX_LOG_FILTERS : MAX_EVENT_FILTERS;
  if (filters.length > limit) return { error: "The saved query and linked filters exceed the filter limit." };
  if (query.kind === "logs" && filters.some((filter) =>
    (filter.op === "exists" && filter.value === false)
    || (filter.op === "in" && filter.value.length > MAX_LOG_IN_VALUES))) {
    return { error: "Logs cannot apply a filter from this link." };
  }

  const savedTime = query.time;
  const time = linked.time && useLinkedTime ? {
    ...linked.time,
    ...(savedTime && "compare" in savedTime ? { compare: savedTime.compare } : {}),
    ...(savedTime && "interval" in savedTime ? { interval: savedTime.interval } : {}),
  } : savedTime;

  // Preserve the saved source and query kind. The checks above enforce the
  // per-kind predicate restrictions before joining the URL constraints.
  return { query: { ...query, ...(time ? { time } : {}), ...(linked.filters.length ? { filters } : {}),
    ...(linked.entity ? { entity_value: linked.entity.id } : {}),
  } as QueryIr };
}
