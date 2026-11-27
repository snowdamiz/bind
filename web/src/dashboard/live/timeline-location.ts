import * as v from "valibot";
import type { EntitiesResult, ReadWindow } from "../../api/dashboard.ts";
import {
  isEventTypeId, querySourceEventIds,
  type EntitiesQuery, type EntityRef, type EntityTimelineQuery, type EventTypeId,
} from "../controls/query-ir.ts";
import {
  isValidEntityKind, isValidEntityValue, resolveDrillDown,
  type DrillDownFilter, type DrillDownProject, type EntityTimelineItemLink,
} from "../inspect/drill-down.ts";
import { EventFilters, ProjectFilters, parseLinkedPredicates, parseLinkedTime } from "./location-filters.ts";

export function parseTimelineLocation(entity: string, id: string, search: string): EntityTimelineQuery | null {
  if (!isValidEntityKind(entity) || !isValidEntityValue(id)) return null;
  const params = new URLSearchParams(search);
  const selectedTime = parseLinkedTime(params);
  if (selectedTime === null) return null;
  const time = selectedTime ?? { range: "24h" };
  const events = params.getAll("event").filter(isEventTypeId);
  if (events.length !== params.getAll("event").length || events.length > 32 || new Set(events).size !== events.length) return null;
  const filters = parseLinkedPredicates(params);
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
