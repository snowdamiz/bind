import {
  canonicalJson,
  isBuiltinGroupByDimension,
  isFieldId,
  isProjectSource,
  isRelativeDuration,
  isRfc3339Instant,
  MAX_EVENT_FILTERS,
  MAX_EVENT_IN_VALUES,
  MAX_LOG_FILTERS,
  MAX_LOG_IN_VALUES,
  MAX_LOG_TEXT_LENGTH,
  queryAcceptsFieldFilters,
  queryRequestKey,
  querySourceEventIds,
  SCOPE_FIELDS,
  type BreakdownQuery,
  type BuiltinGroupByDimension,
  type BuiltinTextFilter,
  type BuiltinTextFilterField,
  type EventFilter,
  type EventGroupByDimension,
  type FieldFilterPredicate,
  type FieldId,
  type FunnelQuery,
  type ItemId,
  type LogIrFilter,
  type ProjectFilter,
  type ProjectSource,
  type QueryIr,
  type QuerySource,
  type ScalarQuery,
  type SeriesQuery,
  type SeriesTimeSpec,
  type TimeRangeSpec,
  type TimeRangeWithCompareSpec,
} from "./query-ir.ts";
import {
  DEFAULT_RELATIVE_RANGE,
  groupSwitchKey,
  type EffectiveItemRequest,
  type FieldFilterControlSpec,
  type FieldFilterSelection,
  type FilterBarSpec,
  type FilterLabelMap,
  type GroupSwitchControlSpec,
  type PageControlState,
  type PageItemBinding,
  type PageTimeState,
  type ScopeSelection,
  type TimeSelection,
} from "./types.ts";

const utf8Encoder = new TextEncoder();

function hasProjectSource<T extends { readonly source: QuerySource }>(
  query: T,
): query is Extract<T, { readonly source: ProjectSource }> {
  return isProjectSource(query.source);
}

export function utf8ByteLength(text: string): number {
  return utf8Encoder.encode(text).length;
}

function compareStrings(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

function compareScalars(a: string | number | boolean, b: string | number | boolean): number {
  const ta = typeof a;
  const tb = typeof b;
  if (ta !== tb) return compareStrings(ta, tb);
  if (typeof a === "number" && typeof b === "number") return a - b;
  if (typeof a === "boolean" && typeof b === "boolean") return Number(a) - Number(b);
  return compareStrings(String(a), String(b));
}

export function normalizeTextValues(values: readonly string[], maxItems = MAX_EVENT_IN_VALUES): string[] {
  const seen = new Set<string>();
  for (const raw of values) {
    const trimmed = raw.trim();
    if (!trimmed || trimmed.length > MAX_LOG_TEXT_LENGTH || utf8ByteLength(trimmed) > MAX_LOG_TEXT_LENGTH) continue;
    seen.add(trimmed);
  }
  return Array.from(seen).sort(compareStrings).slice(0, maxItems);
}

function normalizeScopeDefault(value: string | readonly string[] | undefined): string[] {
  if (value === undefined) return [];
  return normalizeTextValues(typeof value === "string" ? [value] : value);
}

export function normalizeFieldFilterSelection(filter: FieldFilterSelection): FieldFilterSelection | null {
  if (!isFieldId(filter.field)) return null;
  switch (filter.op) {
    case "eq":
    case "ne": {
      if (typeof filter.value === "string") {
        const trimmed = filter.value.trim();
        if (!trimmed || trimmed.length > MAX_LOG_TEXT_LENGTH) return null;
        return { field: filter.field, op: filter.op, value: trimmed };
      }
      if (typeof filter.value === "number" && !Number.isFinite(filter.value)) return null;
      return { field: filter.field, op: filter.op, value: filter.value };
    }
    case "gt":
    case "gte":
    case "lt":
    case "lte": {
      if (typeof filter.value === "string") {
        const trimmed = filter.value.trim();
        if (!trimmed || trimmed.length > MAX_LOG_TEXT_LENGTH) return null;
        return { field: filter.field, op: filter.op, value: trimmed };
      }
      if (!Number.isFinite(filter.value)) return null;
      return { field: filter.field, op: filter.op, value: filter.value };
    }
    case "contains": {
      const trimmed = filter.value.trim();
      if (!trimmed || trimmed.length > MAX_LOG_TEXT_LENGTH) return null;
      return { field: filter.field, op: "contains", value: trimmed };
    }
    case "in": {
      const deduped = new Map<string, string | number | boolean>();
      for (const item of filter.value) {
        if (typeof item === "string") {
          const trimmed = item.trim();
          if (!trimmed || trimmed.length > MAX_LOG_TEXT_LENGTH) continue;
          deduped.set(`s:${trimmed}`, trimmed);
        } else if (typeof item === "number") {
          if (!Number.isFinite(item)) continue;
          deduped.set(`n:${item}`, item);
        } else if (typeof item === "boolean") {
          deduped.set(`b:${item}`, item);
        }
      }
      const values = Array.from(deduped.values()).sort(compareScalars).slice(0, MAX_EVENT_IN_VALUES);
      if (values.length === 0) return null;
      return { field: filter.field, op: "in", value: values };
    }
    case "exists":
      return { field: filter.field, op: "exists", value: Boolean(filter.value) };
  }
}

export function isValidAbsoluteRange(from: string, until: string): boolean {
  if (!isRfc3339Instant(from) || !isRfc3339Instant(until)) return false;
  return Date.parse(from) < Date.parse(until);
}

export function createInitialControlState(spec: FilterBarSpec): PageControlState {
  let selection: TimeSelection = { kind: "relative", range: DEFAULT_RELATIVE_RANGE };
  let compare = false;
  let env: string[] = [];
  let service: string[] = [];
  let release: string[] = [];
  const fieldFilters: Record<FieldId, FieldFilterSelection> = {};
  const groupBy: Record<string, EventGroupByDimension | null> = {};

  spec.controls.forEach((control, index) => {
    switch (control.primitive) {
      case "time_range": {
        if (typeof control.default === "string" && isRelativeDuration(control.default)) {
          selection = { kind: "relative", range: control.default };
        } else if (
          control.default &&
          typeof control.default === "object" &&
          isValidAbsoluteRange(control.default.from, control.default.until)
        ) {
          selection = { kind: "absolute", from: control.default.from, until: control.default.until };
        }
        compare = control.allow_compare === false ? false : Boolean(control.default_compare);
        break;
      }
      case "scope_filter": {
        if (control.default) {
          if (control.default.env !== undefined) env = normalizeScopeDefault(control.default.env);
          if (control.default.service !== undefined) service = normalizeScopeDefault(control.default.service);
          if (control.default.release !== undefined) release = normalizeScopeDefault(control.default.release);
        }
        break;
      }
      case "field_filter": {
        if (control.default) {
          const normalized = normalizeFieldFilterSelection({ ...control.default, field: control.field });
          if (normalized) fieldFilters[control.field] = normalized;
        }
        break;
      }
      case "group_switch": {
        const key = groupSwitchKey(control, index);
        if (control.default === null && control.allow_none) {
          groupBy[key] = null;
        } else if (
          control.default !== undefined &&
          control.default !== null &&
          control.allowed.some((option) => option.value === control.default)
        ) {
          groupBy[key] = control.default;
        }
        break;
      }
    }
  });

  return {
    time: { selection, compare },
    scope: { env, service, release },
    fieldFilters,
    groupBy,
  };
}

export function buildTimeRangeSpec(selection: TimeSelection): TimeRangeSpec {
  if (selection.kind === "relative") {
    return { range: selection.range };
  }
  return { from: selection.from, until: selection.until };
}

export function buildTimeRangeWithCompareSpec(time: PageTimeState): TimeRangeWithCompareSpec {
  const base = buildTimeRangeSpec(time.selection);
  return time.compare ? { ...base, compare: "previous_period" } : base;
}

export function buildSeriesTimeSpec(time: PageTimeState, existingInterval?: SeriesTimeSpec["interval"]): SeriesTimeSpec {
  const base = buildTimeRangeSpec(time.selection);
  if (existingInterval !== undefined && time.compare) {
    return { ...base, interval: existingInterval, compare: "previous_period" };
  }
  if (existingInterval !== undefined) {
    return { ...base, interval: existingInterval };
  }
  if (time.compare) {
    return { ...base, compare: "previous_period" };
  }
  return base;
}

export function buildScopeFilters(
  scope: ScopeSelection,
  maxInValues = MAX_EVENT_IN_VALUES,
): BuiltinTextFilter[] {
  const filters: BuiltinTextFilter[] = [];
  for (const field of SCOPE_FIELDS) {
    const values = normalizeTextValues(scope[field], maxInValues);
    if (values.length === 1) {
      filters.push({ field, op: "eq", value: values[0]! });
    } else if (values.length > 1) {
      filters.push({ field, op: "in", value: values });
    }
  }
  return filters;
}

function fieldControlMap(spec?: FilterBarSpec): {
  order: FieldId[];
  byField: Map<FieldId, FieldFilterControlSpec>;
} {
  const order: FieldId[] = [];
  const byField = new Map<FieldId, FieldFilterControlSpec>();
  if (!spec) return { order, byField };
  for (const control of spec.controls) {
    if (control.primitive === "field_filter") {
      if (!byField.has(control.field)) order.push(control.field);
      byField.set(control.field, control);
    }
  }
  return { order, byField };
}

function buildApplicableFieldFilters(
  query: QueryIr,
  fieldFilters: Readonly<Record<FieldId, FieldFilterSelection>>,
  options?: { spec?: FilterBarSpec; applicableFields?: readonly FieldId[] },
): FieldFilterPredicate[] {
  if (!queryAcceptsFieldFilters(query)) return [];

  const { order, byField } = fieldControlMap(options?.spec);
  const queryEvents = querySourceEventIds(query);
  const extraFields = (Object.keys(fieldFilters) as FieldId[])
    .filter((field) => !byField.has(field))
    .sort(compareStrings);
  const orderedFields: FieldId[] = [...order, ...extraFields];

  const predicates: FieldFilterPredicate[] = [];
  for (const field of orderedFields) {
    const raw = fieldFilters[field];
    if (!raw) continue;
    if (options?.applicableFields && !options.applicableFields.includes(field)) continue;

    const controlSpec = byField.get(field);
    if (controlSpec?.event_types && controlSpec.event_types.length > 0) {
      const overlaps = queryEvents.some((eventId) => controlSpec.event_types!.includes(eventId));
      if (!overlaps) continue;
    }

    const normalized = normalizeFieldFilterSelection(raw);
    if (!normalized) continue;
    predicates.push(normalized);
  }
  return predicates;
}

function mergeFilters<T extends object>(
  base: readonly T[] | undefined,
  added: readonly T[],
  maxFilters: number,
): readonly T[] | undefined {
  if (added.length === 0) return base ? [...base] : undefined;
  const merged: T[] = [];
  const seen = new Set<string>();
  for (const filter of base ?? []) {
    const key = canonicalJson(filter);
    if (!seen.has(key)) {
      seen.add(key);
      merged.push(filter);
    }
  }
  for (const filter of added) {
    if (merged.length >= maxFilters) break;
    const key = canonicalJson(filter);
    if (!seen.has(key)) {
      seen.add(key);
      merged.push(filter);
    }
  }
  return merged;
}

type IndexedGroupSwitch = {
  readonly key: string;
  readonly spec: GroupSwitchControlSpec;
};

function matchingGroupSwitches(
  itemId: ItemId | undefined,
  spec: FilterBarSpec | undefined,
  extraGroupSwitches?: readonly IndexedGroupSwitch[],
): IndexedGroupSwitch[] {
  const result: IndexedGroupSwitch[] = [];
  const seenKeys = new Set<string>();

  if (spec) {
    spec.controls.forEach((control, index) => {
      if (control.primitive !== "group_switch") return;
      if (control.target_items && (!itemId || !control.target_items.includes(itemId))) return;
      const key = groupSwitchKey(control, index);
      if (!seenKeys.has(key)) {
        seenKeys.add(key);
        result.push({ key, spec: control });
      }
    });
  }

  for (const entry of extraGroupSwitches ?? []) {
    if (entry.spec.target_items && (!itemId || !entry.spec.target_items.includes(itemId))) continue;
    if (!seenKeys.has(entry.key)) {
      seenKeys.add(entry.key);
      result.push(entry);
    }
  }

  return result;
}

function applyBreakdownGroupBy(
  query: BreakdownQuery,
  selected: EventGroupByDimension | null,
  slot: 0 | 1,
): BreakdownQuery {
  // Breakdown requires at least one group_by dimension in query-ir.schema.json.
  if (selected === null) return query;
  if (hasProjectSource(query)) {
    if (!isBuiltinGroupByDimension(selected)) return query;
    const current = [...query.group_by];
    const targetSlot = Math.min(slot, current.length - 1);
    const previous = current[targetSlot];
    if (current.length === 2) {
      const otherSlot = targetSlot === 0 ? 1 : 0;
      if (current[otherSlot] === selected) {
        const swapped: BuiltinGroupByDimension[] = [current[1]!, current[0]!];
        const nextSort =
          query.sort && query.sort.by === previous ? { ...query.sort, by: selected } : query.sort;
        return nextSort
          ? { ...query, group_by: swapped, sort: nextSort }
          : { ...query, group_by: swapped };
      }
    }
    current[targetSlot] = selected;
    const nextSort =
      query.sort && query.sort.by === previous ? { ...query.sort, by: selected } : query.sort;
    return nextSort
      ? { ...query, group_by: current, sort: nextSort }
      : { ...query, group_by: current };
  }

  const current = [...query.group_by];
  const targetSlot = Math.min(slot, current.length - 1);
  const previous = current[targetSlot];
  if (current.length === 2) {
    const otherSlot = targetSlot === 0 ? 1 : 0;
    if (current[otherSlot] === selected) {
      const swapped: EventGroupByDimension[] = [current[1]!, current[0]!];
      const nextSort =
        query.sort && query.sort.by === previous ? { ...query.sort, by: selected } : query.sort;
      return nextSort
        ? { ...query, group_by: swapped, sort: nextSort }
        : { ...query, group_by: swapped };
    }
  }
  current[targetSlot] = selected;
  const nextSort =
    query.sort && query.sort.by === previous ? { ...query.sort, by: selected } : query.sort;
  return nextSort
    ? { ...query, group_by: current, sort: nextSort }
    : { ...query, group_by: current };
}

function applySeriesGroupBy(
  query: SeriesQuery,
  selected: EventGroupByDimension | null,
  slot: 0 | 1,
): SeriesQuery {
  if (selected === null) {
    return { ...query, group_by: [] };
  }
  if (hasProjectSource(query)) {
    if (!isBuiltinGroupByDimension(selected)) return query;
    const current = [...(query.group_by ?? [])];
    if (current.length === 0) return { ...query, group_by: [selected] };
    if (current.length === 1) {
      if (slot === 1 && current[0] !== selected) return { ...query, group_by: [current[0]!, selected] };
      return { ...query, group_by: [selected] };
    }
    const otherSlot = slot === 0 ? 1 : 0;
    if (current[otherSlot] === selected) return { ...query, group_by: [current[1]!, current[0]!] };
    current[slot] = selected;
    return { ...query, group_by: current };
  }

  const current = [...(query.group_by ?? [])];
  if (current.length === 0) return { ...query, group_by: [selected] };
  if (current.length === 1) {
    if (slot === 1 && current[0] !== selected) return { ...query, group_by: [current[0]!, selected] };
    return { ...query, group_by: [selected] };
  }
  const otherSlot = slot === 0 ? 1 : 0;
  if (current[otherSlot] === selected) return { ...query, group_by: [current[1]!, current[0]!] };
  current[slot] = selected;
  return { ...query, group_by: current };
}

function applyFunnelGroupBy(query: FunnelQuery, selected: EventGroupByDimension | null): FunnelQuery {
  if (selected === null) return { ...query, group_by: [] };
  return { ...query, group_by: [selected] };
}

export type ApplyControlOptions = {
  readonly itemId?: ItemId;
  readonly spec?: FilterBarSpec;
  readonly applicableFields?: readonly FieldId[];
  readonly extraGroupSwitches?: readonly IndexedGroupSwitch[];
};

export function applyControlsToQuery<Q extends QueryIr>(
  query: Q,
  state: PageControlState,
  options?: ApplyControlOptions,
): Q {
  const base: QueryIr = query;
  const hasTimeControl = !options?.spec || options.spec.controls.some((control) => control.primitive === "time_range");
  const scopeFilters = buildScopeFilters(
    state.scope,
    base.kind === "logs" ? MAX_LOG_IN_VALUES : MAX_EVENT_IN_VALUES,
  );
  const fieldFilters = buildApplicableFieldFilters(base, state.fieldFilters, {
    ...(options?.spec ? { spec: options.spec } : {}),
    ...(options?.applicableFields ? { applicableFields: options.applicableFields } : {}),
  });

  let updated: QueryIr;

  switch (base.kind) {
    case "scalar": {
      const timed = hasTimeControl ? { ...base, time: buildTimeRangeWithCompareSpec(state.time) } : base;
      if (hasProjectSource(timed)) {
        const filters = mergeFilters<ProjectFilter>(timed.filters, scopeFilters, MAX_EVENT_FILTERS);
        updated = filters !== undefined ? { ...timed, filters } : timed;
      } else {
        const filters = mergeFilters<EventFilter>(
          timed.filters,
          [...scopeFilters, ...fieldFilters],
          MAX_EVENT_FILTERS,
        );
        updated = filters !== undefined ? { ...timed, filters } : timed;
      }
      break;
    }
    case "series": {
      const timed = hasTimeControl ? { ...base, time: buildSeriesTimeSpec(state.time, base.time.interval) } : base;
      if (hasProjectSource(timed)) {
        const filters = mergeFilters<ProjectFilter>(timed.filters, scopeFilters, MAX_EVENT_FILTERS);
        updated = filters !== undefined ? { ...timed, filters } : timed;
      } else {
        const filters = mergeFilters<EventFilter>(
          timed.filters,
          [...scopeFilters, ...fieldFilters],
          MAX_EVENT_FILTERS,
        );
        updated = filters !== undefined ? { ...timed, filters } : timed;
      }
      break;
    }
    case "breakdown": {
      const timed = hasTimeControl ? { ...base, time: buildTimeRangeWithCompareSpec(state.time) } : base;
      if (hasProjectSource(timed)) {
        const filters = mergeFilters<ProjectFilter>(timed.filters, scopeFilters, MAX_EVENT_FILTERS);
        updated = filters !== undefined ? { ...timed, filters } : timed;
      } else {
        const filters = mergeFilters<EventFilter>(
          timed.filters,
          [...scopeFilters, ...fieldFilters],
          MAX_EVENT_FILTERS,
        );
        updated = filters !== undefined ? { ...timed, filters } : timed;
      }
      break;
    }
    case "funnel": {
      const time = hasTimeControl ? buildTimeRangeWithCompareSpec(state.time) : base.time;
      const filters = mergeFilters<EventFilter>(
        base.filters,
        [...scopeFilters, ...fieldFilters],
        MAX_EVENT_FILTERS,
      );
      updated = filters !== undefined ? { ...base, time, filters } : { ...base, time };
      break;
    }
    case "retention": {
      const time = hasTimeControl ? buildTimeRangeWithCompareSpec(state.time) : base.time;
      const filters = mergeFilters<EventFilter>(
        base.filters,
        [...scopeFilters, ...fieldFilters],
        MAX_EVENT_FILTERS,
      );
      updated = filters !== undefined ? { ...base, time, filters } : { ...base, time };
      break;
    }
    case "distribution": {
      const timed = hasTimeControl ? { ...base, time: buildTimeRangeWithCompareSpec(state.time) } : base;
      const filters = mergeFilters<EventFilter>(
        base.filters,
        [...scopeFilters, ...fieldFilters],
        MAX_EVENT_FILTERS,
      );
      updated = filters !== undefined ? { ...timed, filters } : timed;
      break;
    }
    case "rows": {
      const timed = hasTimeControl ? { ...base, time: buildTimeRangeSpec(state.time.selection) } : base;
      const filters = mergeFilters<EventFilter>(
        base.filters,
        [...scopeFilters, ...fieldFilters],
        MAX_EVENT_FILTERS,
      );
      updated = filters !== undefined ? { ...timed, filters } : timed;
      break;
    }
    case "logs": {
      const timed = hasTimeControl ? { ...base, time: buildTimeRangeSpec(state.time.selection) } : base;
      const logScopeFilters: LogIrFilter[] = scopeFilters.map((filter) =>
        filter.op === "exists"
          ? { field: filter.field, op: "exists", value: true }
          : filter,
      );
      const filters = mergeFilters<LogIrFilter>(base.filters, logScopeFilters, MAX_LOG_FILTERS);
      updated = filters !== undefined ? { ...timed, filters } : timed;
      break;
    }
    case "entities": {
      const time = hasTimeControl ? buildTimeRangeWithCompareSpec(state.time) : base.time;
      const filters = mergeFilters<EventFilter>(
        base.filters,
        [...scopeFilters, ...fieldFilters],
        MAX_EVENT_FILTERS,
      );
      updated = filters !== undefined ? { ...base, time, filters } : { ...base, time };
      break;
    }
    case "entity_timeline": {
      const time = hasTimeControl ? buildTimeRangeSpec(state.time.selection) : base.time;
      if (hasProjectSource(base)) {
        const filters = mergeFilters<ProjectFilter>(base.filters, scopeFilters, MAX_EVENT_FILTERS);
        updated = filters !== undefined ? { ...base, time, filters } : { ...base, time };
      } else {
        const filters = mergeFilters<EventFilter>(
          base.filters,
          [...scopeFilters, ...fieldFilters],
          MAX_EVENT_FILTERS,
        );
        updated = filters !== undefined ? { ...base, time, filters } : { ...base, time };
      }
      break;
    }
  }

  const groupSwitches = matchingGroupSwitches(options?.itemId, options?.spec, options?.extraGroupSwitches);
  for (const { key, spec } of groupSwitches) {
    if (!Object.hasOwn(state.groupBy, key)) continue;
    const selected = state.groupBy[key];
    if (selected === undefined) continue;
    if (selected === null && !spec.allow_none) continue;
    if (selected !== null && !spec.allowed.some((option) => option.value === selected)) continue;

    if (updated.kind === "breakdown") {
      updated = applyBreakdownGroupBy(updated, selected, spec.slot ?? 0);
    } else if (updated.kind === "series") {
      updated = applySeriesGroupBy(updated, selected, spec.slot ?? 0);
    } else if (updated.kind === "funnel") {
      updated = applyFunnelGroupBy(updated, selected);
    }
  }

  return updated as Q;
}

const SCOPE_LABELS: Record<BuiltinTextFilterField, string> = {
  env: "env",
  service: "service",
  release: "release",
};

const OP_TEXT: Record<FieldFilterSelection["op"], string> = {
  eq: "=",
  ne: "!=",
  in: "in",
  gt: ">",
  gte: ">=",
  lt: "<",
  lte: "<=",
  contains: "contains",
  exists: "exists",
};

export function describeFieldFilter(filter: FieldFilterSelection, labels?: FilterLabelMap): string {
  const fieldLabel = labels?.[filter.field] ?? filter.field;
  if (filter.op === "exists") {
    return filter.value ? `${fieldLabel} exists` : `${fieldLabel} is empty`;
  }
  if (filter.op === "in") {
    return `${fieldLabel} in (${filter.value.map(String).join(", ")})`;
  }
  return `${fieldLabel} ${OP_TEXT[filter.op]} ${String(filter.value)}`;
}

export function summarizeActiveFilters(
  state: PageControlState,
  options?: { spec?: FilterBarSpec; labels?: FilterLabelMap },
): string {
  const parts: string[] = [];
  for (const field of SCOPE_FIELDS) {
    const values = normalizeTextValues(state.scope[field]);
    if (values.length === 1) {
      parts.push(`${SCOPE_LABELS[field]} = ${values[0]}`);
    } else if (values.length > 1) {
      parts.push(`${SCOPE_LABELS[field]} in (${values.join(", ")})`);
    }
  }

  const labelMap: Record<string, string> = { ...(options?.labels ?? {}) };
  if (options?.spec) {
    for (const control of options.spec.controls) {
      if (control.primitive === "field_filter" && control.label && !labelMap[control.field]) {
        labelMap[control.field] = control.label;
      }
    }
  }

  const { order, byField } = fieldControlMap(options?.spec);
  const extraFields = (Object.keys(state.fieldFilters) as FieldId[])
    .filter((field) => !byField.has(field))
    .sort(compareStrings);
  for (const field of [...order, ...extraFields]) {
    const filter = state.fieldFilters[field];
    if (!filter) continue;
    const normalized = normalizeFieldFilterSelection(filter);
    if (!normalized) continue;
    parts.push(describeFieldFilter(normalized, labelMap));
  }

  if (parts.length === 0 && (!options?.spec || options.spec.controls.some((control) => control.primitive === "time_range"))) {
    const t = state.time.selection;
    return t.kind === "relative" ? `time = ${t.range}` : `time = ${t.from}..${t.until}`;
  }
  return parts.join(", ");
}

export function deriveEffectiveItemRequests(
  items: readonly PageItemBinding[],
  state: PageControlState,
  options?: {
    spec?: FilterBarSpec;
    labels?: FilterLabelMap;
    extraGroupSwitches?: readonly IndexedGroupSwitch[];
  },
): EffectiveItemRequest[] {
  const requests: EffectiveItemRequest[] = [];
  const activeFilterSummary = summarizeActiveFilters(state, {
    ...(options?.spec ? { spec: options.spec } : {}),
    ...(options?.labels ? { labels: options.labels } : {}),
  });

  for (const item of items) {
    if (item.primitive === "alert_list") {
      // alert_list has query kind "none" (Section 7); it never issues a query request.
      continue;
    }

    if (item.primitive === "note") {
      if (!item.bindings) continue;
      const bindingNames = Object.keys(item.bindings).sort(compareStrings);
      for (const name of bindingNames) {
        const binding = item.bindings[name];
        if (!binding) continue;
        const effectiveQuery = applyControlsToQuery<ScalarQuery>(binding.query, state, {
          itemId: item.id,
          ...(options?.spec ? { spec: options.spec } : {}),
          ...(binding.applicableFields ? { applicableFields: binding.applicableFields } : {}),
        });
        requests.push({
          requestId: `${item.id}:${name}`,
          itemId: item.id,
          bindingKey: name,
          primitive: "note",
          query: effectiveQuery,
          requestKey: queryRequestKey(effectiveQuery),
          activeFilterSummary,
        });
      }
      continue;
    }

    const effectiveQuery = applyControlsToQuery(item.query, state, {
      itemId: item.id,
      ...(options?.spec ? { spec: options.spec } : {}),
      ...(item.applicableFields ? { applicableFields: item.applicableFields } : {}),
      ...(options?.extraGroupSwitches ? { extraGroupSwitches: options.extraGroupSwitches } : {}),
    });

    requests.push({
      requestId: item.id,
      itemId: item.id,
      bindingKey: null,
      primitive: item.primitive,
      query: effectiveQuery,
      requestKey: queryRequestKey(effectiveQuery),
      activeFilterSummary,
    });
  }

  return requests;
}

export function controlStateKey(state: PageControlState): string {
  return canonicalJson(state);
}

export function isStateModifiedFromDefaults(state: PageControlState, defaults: PageControlState): boolean {
  return controlStateKey(state) !== controlStateKey(defaults);
}
