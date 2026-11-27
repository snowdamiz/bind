import { isValidAbsoluteRange, normalizeFieldFilterSelection, normalizeTextValues } from "./apply.ts";
import {
  isRelativeDuration,
  type BuiltinTextFilterField,
  type EventGroupByDimension,
  type FieldId,
} from "./query-ir.ts";
import type { FieldFilterSelection, PageControlState, TimeSelection } from "./types.ts";

export function withTimeSelection(state: PageControlState, selection: TimeSelection): PageControlState {
  if (selection.kind === "relative") {
    if (!isRelativeDuration(selection.range)) return state;
  } else if (!isValidAbsoluteRange(selection.from, selection.until)) {
    return state;
  }
  return {
    ...state,
    time: { ...state.time, selection },
  };
}

export function withCompare(state: PageControlState, compare: boolean): PageControlState {
  return {
    ...state,
    time: { ...state.time, compare },
  };
}

export function withToggledCompare(state: PageControlState): PageControlState {
  return withCompare(state, !state.time.compare);
}

export function withScopeField(
  state: PageControlState,
  field: BuiltinTextFilterField,
  values: readonly string[],
): PageControlState {
  return {
    ...state,
    scope: { ...state.scope, [field]: normalizeTextValues(values) },
  };
}

export function withToggledScopeValue(
  state: PageControlState,
  field: BuiltinTextFilterField,
  value: string,
): PageControlState {
  const trimmed = value.trim();
  if (!trimmed) return state;
  const current = state.scope[field];
  const next = current.includes(trimmed)
    ? current.filter((item) => item !== trimmed)
    : normalizeTextValues([...current, trimmed]);
  return {
    ...state,
    scope: { ...state.scope, [field]: next },
  };
}

export function withoutScopeField(state: PageControlState, field: BuiltinTextFilterField): PageControlState {
  return withScopeField(state, field, []);
}

export function withFieldFilter(state: PageControlState, filter: FieldFilterSelection): PageControlState {
  const normalized = normalizeFieldFilterSelection(filter);
  if (!normalized) return state;
  return {
    ...state,
    fieldFilters: { ...state.fieldFilters, [normalized.field]: normalized },
  };
}

export function withoutFieldFilter(state: PageControlState, field: FieldId): PageControlState {
  if (!Object.hasOwn(state.fieldFilters, field)) return state;
  const next = { ...state.fieldFilters };
  delete next[field];
  return {
    ...state,
    fieldFilters: next,
  };
}

export function withGroupBy(
  state: PageControlState,
  switchKey: string,
  dimension: EventGroupByDimension | null,
): PageControlState {
  return {
    ...state,
    groupBy: { ...state.groupBy, [switchKey]: dimension },
  };
}
