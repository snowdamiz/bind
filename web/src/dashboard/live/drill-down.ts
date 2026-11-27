import type { QueryRow, ReadWindow } from "../../api/dashboard.ts";
import { formatInstant } from "../../logs/time.ts";
import { isFieldId, querySourceEventIds, SCOPE_FIELDS, type QueryIr } from "../controls/query-ir.ts";
import { resolveDrillDown, type DrillDownFilter, type DrillDownProject, type ItemLink } from "../inspect/drill-down.ts";
import { linkedPageHref, type LinkedEntity } from "./page-drill-down.ts";
import { scopedTimelineHref } from "./timeline-location.ts";

export type DrillDestination = { href: string; label: string };
type Scalar = string | number | boolean;
const scopeFields = new Set<string>(SCOPE_FIELDS);

function equalities(fields: readonly string[], row: QueryRow, key: (field: string, index: number) => string): DrillDownFilter[] | null {
  const filters: DrillDownFilter[] = [];
  for (const [index, field] of fields.entries()) {
    const value = row[key(field, index)];
    if ((scopeFields.has(field) && typeof value === "string")
      || (field === "severity" && typeof value === "number")
      || (isFieldId(field) && (typeof value === "boolean" || typeof value === "number" || typeof value === "string"))) {
      filters.push({ field, op: "eq", value });
    } else {
      return null;
    }
  }
  return filters;
}

// Log filter editing unions equality choices. A drill-down intersects the
// original query's predicates with the selected group instead.
function intersectMembership(filters: readonly DrillDownFilter[]): DrillDownFilter[] | null {
  const membership = new Map<string, readonly Scalar[]>();
  const result: DrillDownFilter[] = [];
  for (const filter of filters) {
    const values = filter.op === "in" && Array.isArray(filter.value) ? filter.value as readonly Scalar[]
      : filter.op === "eq" && (typeof filter.value === "string" || typeof filter.value === "number" || typeof filter.value === "boolean")
        ? [filter.value] : undefined;
    if (!values) {
      result.push(filter);
      continue;
    }
    const earlier = membership.get(filter.field);
    const remaining = earlier ? earlier.filter((value) => values.includes(value)) : values;
    if (!remaining.length) return null;
    membership.set(filter.field, remaining);
  }
  for (const [field, values] of membership) {
    if (values.length === 1) result.push({ field, op: "eq", value: values[0]! });
    else result.push({ field, op: "in", value: values });
  }
  return result;
}

function entityFromRow(query: QueryIr, row: QueryRow): LinkedEntity | undefined {
  if (query.kind === "entities" && typeof row.entity_value === "string" && row.entity_value) {
    return { kind: query.entity, id: row.entity_value };
  }
  if (query.kind !== "rows") return undefined;
  if (typeof row.actor === "string" && row.actor) return { kind: "actor", id: row.actor };
  if (typeof row.account === "string" && row.account) return { kind: "account", id: row.account };
  return undefined;
}

export function liveDrillDown(project: DrillDownProject, link: ItemLink, query: QueryIr,
  row: QueryRow, dimensions: readonly string[], exactWindow?: ReadWindow): DrillDestination | null {
  const sources = new Set(link.filters_from ?? ["time", "scope", "group"]);
  const window = sources.has("time") ? exactWindow : undefined;
  if (sources.has("time") && !window) return null;
  const filters: DrillDownFilter[] = query.filters?.filter((value) => sources.has("filters")
    || (sources.has("scope") && scopeFields.has(value.field))) ?? [];
  if (sources.has("group")) {
    if (row.is_other) return null;
    const fields = query.kind === "rows" ? Object.keys(row).filter((field) => scopeFields.has(field) || field === "severity") : dimensions;
    if (link.to === "logs" && !fields.length) return null;
    const group = equalities(fields, row, query.kind === "rows" ? (field) => field : (_, index) => `d${index}`);
    if (!group) return null;
    filters.push(...group);
  }

  if (link.to === "logs") {
    if (sources.has("entity")) return null;
    const applied = intersectMembership(filters);
    if (!applied) return null;
    const to = resolveDrillDown({ to: "logs", filters_from: ["time", "filters"] }, {
      project, filters: applied,
      ...(window ? { time: { kind: "absolute", from: formatInstant(BigInt(window.from_ns)), until: formatInstant(BigInt(window.until_ns)) } } : {}),
    });
    return to?.kind === "logs" && to.droppedFilters.length === 0 && (!window || to.appliedSources.includes("time"))
      ? { href: to.href, label: "Open logs" } : null;
  }
  if (link.to === "entity_timeline" && query.kind === "rows") {
    const entity = link.entity ?? (typeof row.actor === "string" && row.actor ? "actor" : "account");
    if (entity !== "actor" && entity !== "account") return null;
    const value = row[entity];
    if (typeof value !== "string" || !value) return null;
    const href = scopedTimelineHref(project, entity, value, querySourceEventIds(query), filters, window);
    return href ? { href, label: `Open ${entity} timeline` } : null;
  }
  if (link.to === "page") {
    const entity = sources.has("entity") ? entityFromRow(query, row) : undefined;
    if (sources.has("entity") && !entity) return null;
    const href = linkedPageHref(project, link, filters, window, entity);
    return href ? { href, label: "Open dashboard page" } : null;
  }
  return null;
}
