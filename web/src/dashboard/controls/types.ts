import type {
  BuiltinTextFilterField,
  EventGroupByDimension,
  EventTypeId,
  FieldId,
  ItemId,
  QueryBackedDisplayPrimitive,
  QueryIr,
  RelativeDuration,
  ScalarQuery,
} from "./query-ir.ts";

export type ControlPrimitive =
  | "filter_bar"
  | "time_range"
  | "field_filter"
  | "scope_filter"
  | "group_switch";

export type TimeRangePreset = {
  readonly range: RelativeDuration;
  readonly label: string;
};

export const DEFAULT_TIME_RANGE_PRESETS: readonly TimeRangePreset[] = [
  { range: "15m", label: "Last 15 minutes" },
  { range: "1h", label: "Last hour" },
  { range: "6h", label: "Last 6 hours" },
  { range: "24h", label: "Last 24 hours" },
  { range: "7d", label: "Last 7 days" },
  { range: "30d", label: "Last 30 days" },
  { range: "90d", label: "Last 90 days" },
];

export const DEFAULT_RELATIVE_RANGE: RelativeDuration = "24h";

export type TimeSelection =
  | { readonly kind: "relative"; readonly range: RelativeDuration }
  | { readonly kind: "absolute"; readonly from: string; readonly until: string };

export type PageTimeState = {
  readonly selection: TimeSelection;
  readonly compare: boolean;
};

export type TimeRangeControlSpec = {
  readonly primitive: "time_range";
  readonly default?: RelativeDuration | { readonly from: string; readonly until: string };
  readonly default_compare?: boolean;
  readonly allow_compare?: boolean;
  readonly presets?: readonly TimeRangePreset[];
  readonly label?: string;
};

export type ScopeDefaultValues = {
  readonly env?: string | readonly string[];
  readonly service?: string | readonly string[];
  readonly release?: string | readonly string[];
};

export type ScopeFilterControlSpec = {
  readonly primitive: "scope_filter";
  readonly default?: ScopeDefaultValues;
  readonly fields?: readonly BuiltinTextFilterField[];
  readonly label?: string;
};

export type ScopeSelection = {
  readonly env: readonly string[];
  readonly service: readonly string[];
  readonly release: readonly string[];
};

export type FieldValueType = "string" | "number" | "boolean";

export type FieldFilterSelection =
  | { readonly field: FieldId; readonly op: "eq" | "ne"; readonly value: string | number | boolean }
  | { readonly field: FieldId; readonly op: "gt" | "gte" | "lt" | "lte"; readonly value: number | string }
  | { readonly field: FieldId; readonly op: "contains"; readonly value: string }
  | { readonly field: FieldId; readonly op: "in"; readonly value: readonly (string | number | boolean)[] }
  | { readonly field: FieldId; readonly op: "exists"; readonly value: boolean };

export type FieldFilterOp = FieldFilterSelection["op"];

export type FieldFilterControlSpec = {
  readonly primitive: "field_filter";
  readonly field: FieldId;
  readonly label?: string;
  readonly value_type?: FieldValueType;
  readonly operators?: readonly FieldFilterOp[];
  readonly default?: FieldFilterSelection;
  /** Optional event types that carry this field; when set, only queries reading these events receive this filter. */
  readonly event_types?: readonly EventTypeId[];
};

export type GroupSwitchOption = {
  readonly value: EventGroupByDimension;
  readonly label: string;
};

export type GroupSwitchControlSpec = {
  readonly primitive: "group_switch";
  readonly id?: string;
  readonly label?: string;
  readonly allowed: readonly GroupSwitchOption[];
  readonly default?: EventGroupByDimension | null;
  readonly allow_none?: boolean;
  /** Restrict this switch to specific items; when omitted, applies to all compatible groupable items on the page. */
  readonly target_items?: readonly ItemId[];
  /** Target group_by slot for 2D breakdowns (defaults to 0). */
  readonly slot?: 0 | 1;
};

export type FilterBarControlSpec =
  | TimeRangeControlSpec
  | ScopeFilterControlSpec
  | FieldFilterControlSpec
  | GroupSwitchControlSpec;

export type FilterBarSpec = {
  readonly controls: readonly FilterBarControlSpec[];
};

export type PageControlState = {
  readonly time: PageTimeState;
  readonly scope: ScopeSelection;
  readonly fieldFilters: Readonly<Record<FieldId, FieldFilterSelection>>;
  readonly groupBy: Readonly<Record<string, EventGroupByDimension | null>>;
};

export type ControlSuggestions = {
  readonly scope?: {
    readonly env?: readonly string[];
    readonly service?: readonly string[];
    readonly release?: readonly string[];
  };
  readonly fields?: Readonly<Record<FieldId, readonly (string | number | boolean)[]>>;
};

export type QueryBackedItemSpec = {
  readonly id: ItemId;
  readonly primitive: QueryBackedDisplayPrimitive;
  readonly query: QueryIr;
  readonly applicableFields?: readonly FieldId[];
};

export type NoteScalarBindingSpec = {
  readonly query: ScalarQuery;
  readonly applicableFields?: readonly FieldId[];
};

export type NoteBoundItemSpec = {
  readonly id: ItemId;
  readonly primitive: "note";
  readonly bindings?: Readonly<Record<string, NoteScalarBindingSpec>>;
};

export type StaticItemSpec = {
  readonly id: ItemId;
  readonly primitive: "alert_list";
};

export type PageItemBinding = QueryBackedItemSpec | NoteBoundItemSpec | StaticItemSpec;

export type EffectiveItemRequest = {
  readonly requestId: string;
  readonly itemId: ItemId;
  readonly bindingKey: string | null;
  readonly primitive: QueryBackedDisplayPrimitive | "note";
  readonly query: QueryIr;
  readonly requestKey: string;
  readonly activeFilterSummary: string;
};

export type FilterLabelMap = Readonly<Record<string, string>>;

export function groupSwitchKey(spec: GroupSwitchControlSpec, index?: number): string {
  if (spec.id) return spec.id;
  if (spec.target_items && spec.target_items.length === 1) return spec.target_items[0]!;
  return index === undefined ? "page" : `group_switch_${index}`;
}
