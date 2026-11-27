import { describe, expect, it } from "vitest";
import {
  applyControlsToQuery,
  createInitialControlState,
  deriveEffectiveItemRequests,
  isStateModifiedFromDefaults,
  queryRequestKey,
  summarizeActiveFilters,
  withFieldFilter,
  withGroupBy,
  withoutFieldFilter,
  withoutScopeField,
  withTimeSelection,
  withToggledCompare,
  withToggledScopeValue,
  type BreakdownQuery,
  type DistributionQuery,
  type EntitiesQuery,
  type EntityTimelineQuery,
  type FilterBarSpec,
  type FunnelQuery,
  type LogsItemQuery,
  type PageItemBinding,
  type RetentionQuery,
  type RowsQuery,
  type ScalarQuery,
  type SeriesQuery,
} from "./index.ts";

const EVT_ORDER_PAID = "evt_01JD8Q2KZZ" as const;
const EVT_CHECKOUT_STARTED = "evt_01JD8Q2KAA" as const;
const FLD_AMOUNT = "fld_01JD8Q2M9B" as const;
const FLD_PLAN = "fld_01JD8Q2M9F" as const;
const FLD_REGION = "fld_01JD8Q2M9G" as const;

const PAGE_SPEC: FilterBarSpec = {
  controls: [
    { primitive: "time_range", default: "30d", default_compare: false, allow_compare: true },
    { primitive: "scope_filter", default: { env: "production" } },
    {
      primitive: "field_filter",
      field: FLD_PLAN,
      label: "Plan",
      event_types: [EVT_ORDER_PAID],
    },
    {
      primitive: "group_switch",
      id: "breakdown_dim",
      label: "Group by",
      allowed: [
        { value: FLD_PLAN, label: "Plan" },
        { value: "service", label: "Service" },
        { value: "env", label: "Environment" },
      ],
      default: FLD_PLAN,
      target_items: ["itm_01JDA0V7Q2", "itm_01JDA0V7Q3"],
    },
  ],
};

describe("createInitialControlState", () => {
  it("hydrates defaults from a Section 7 filter_bar spec", () => {
    const state = createInitialControlState(PAGE_SPEC);
    expect(state).toEqual({
      time: { selection: { kind: "relative", range: "30d" }, compare: false },
      scope: { env: ["production"], service: [], release: [] },
      fieldFilters: {},
      groupBy: { breakdown_dim: FLD_PLAN },
    });
  });

  it("supports absolute time defaults and deduplicated sorted scope arrays", () => {
    const state = createInitialControlState({
      controls: [
        {
          primitive: "time_range",
          default: { from: "2026-11-01T00:00:00Z", until: "2026-11-08T00:00:00Z" },
          default_compare: true,
        },
        {
          primitive: "scope_filter",
          default: { service: ["checkout", "api", "checkout", "  "] },
        },
      ],
    });
    expect(state.time).toEqual({
      selection: {
        kind: "absolute",
        from: "2026-11-01T00:00:00Z",
        until: "2026-11-08T00:00:00Z",
      },
      compare: true,
    });
    expect(state.scope.service).toEqual(["api", "checkout"]);
  });

  it("forces compare off when allow_compare is false", () => {
    const state = createInitialControlState({
      controls: [{ primitive: "time_range", default: "7d", default_compare: true, allow_compare: false }],
    });
    expect(state.time.compare).toBe(false);
  });
});

describe("applyControlsToQuery across all 10 Query IR kinds", () => {
  const scalarQuery: ScalarQuery = {
    kind: "scalar",
    source: { event: EVT_ORDER_PAID },
    measures: [{ name: "revenue", agg: "sum", field: FLD_AMOUNT }],
    filters: [{ field: "env", op: "eq", value: "production" }],
    time: { range: "7d" },
  };

  const projectScalarQuery: ScalarQuery = {
    kind: "scalar",
    source: { scope: "project" },
    measures: [{ name: "errors", agg: "count", where: [{ field: "severity", op: "gte", value: 17 }] }],
    time: { range: "7d" },
  };

  const seriesQuery: SeriesQuery = {
    kind: "series",
    source: { event: EVT_ORDER_PAID },
    measures: [{ name: "orders", agg: "count" }],
    group_by: [],
    time: { range: "7d", interval: "auto" },
  };

  const breakdownQuery: BreakdownQuery = {
    kind: "breakdown",
    source: { event: EVT_ORDER_PAID },
    measures: [{ name: "revenue", agg: "sum", field: FLD_AMOUNT }],
    group_by: [FLD_PLAN],
    sort: { by: FLD_PLAN, direction: "asc" },
    time: { range: "7d" },
  };

  const heatmapBreakdownQuery: BreakdownQuery = {
    kind: "breakdown",
    source: { event: EVT_ORDER_PAID },
    measures: [{ name: "orders", agg: "count" }],
    group_by: [FLD_PLAN, "service"],
    time: { range: "7d" },
  };

  const funnelQuery: FunnelQuery = {
    kind: "funnel",
    source: { events: [EVT_CHECKOUT_STARTED, EVT_ORDER_PAID] },
    steps: [{ event: EVT_CHECKOUT_STARTED }, { event: EVT_ORDER_PAID }],
    window: "1h",
    time: { range: "7d" },
  };

  const retentionQuery: RetentionQuery = {
    kind: "retention",
    source: { event: EVT_ORDER_PAID },
    cohort: { event: EVT_ORDER_PAID },
    period: "day",
    periods: 7,
    time: { range: "30d" },
  };

  const distributionQuery: DistributionQuery = {
    kind: "distribution",
    source: { event: EVT_ORDER_PAID },
    field: FLD_AMOUNT,
    buckets: 20,
    percentiles: ["p50", "p95"],
    time: { range: "7d" },
  };

  const rowsQuery: RowsQuery = {
    kind: "rows",
    source: { event: EVT_ORDER_PAID },
    fields: ["ts", "service", FLD_AMOUNT],
    limit: 50,
    time: { range: "24h" },
  };

  const logsQuery: LogsItemQuery = {
    kind: "logs",
    source: { scope: "project" },
    filters: [{ field: "severity", op: "gte", value: 17 }],
    limit: 100,
    time: { range: "1h" },
  };

  const entitiesQuery: EntitiesQuery = {
    kind: "entities",
    source: { event: EVT_ORDER_PAID },
    entity: "account",
    measures: [{ name: "revenue", agg: "sum", field: FLD_AMOUNT }],
    time: { range: "30d" },
  };

  const timelineQuery: EntityTimelineQuery = {
    kind: "entity_timeline",
    source: { scope: "project" },
    entity: "actor",
    entity_value: "usr_42",
    time: { range: "24h" },
  };

  it("updates time range and adds compare only to comparison-capable kinds", () => {
    const state = {
      ...createInitialControlState(PAGE_SPEC),
      time: { selection: { kind: "relative" as const, range: "7d" as const }, compare: true },
    };

    expect(applyControlsToQuery(scalarQuery, state, { spec: PAGE_SPEC }).time).toEqual({
      range: "7d",
      compare: "previous_period",
    });
    // Series preserves existing interval alongside new range & compare.
    expect(applyControlsToQuery(seriesQuery, state, { spec: PAGE_SPEC }).time).toEqual({
      range: "7d",
      interval: "auto",
      compare: "previous_period",
    });
    expect(applyControlsToQuery(breakdownQuery, state, { spec: PAGE_SPEC }).time).toEqual({
      range: "7d",
      compare: "previous_period",
    });
    expect(applyControlsToQuery(funnelQuery, state, { spec: PAGE_SPEC }).time).toEqual({
      range: "7d",
      compare: "previous_period",
    });
    expect(applyControlsToQuery(retentionQuery, state, { spec: PAGE_SPEC }).time).toEqual({
      range: "7d",
      compare: "previous_period",
    });
    expect(applyControlsToQuery(distributionQuery, state, { spec: PAGE_SPEC }).time).toEqual({
      range: "7d",
      compare: "previous_period",
    });
    expect(applyControlsToQuery(entitiesQuery, state, { spec: PAGE_SPEC }).time).toEqual({
      range: "7d",
      compare: "previous_period",
    });

    // rows, logs, and entity_timeline use TimeRangeSpec and must never emit compare.
    const effRows = applyControlsToQuery(rowsQuery, state, { spec: PAGE_SPEC });
    const effLogs = applyControlsToQuery(logsQuery, state, { spec: PAGE_SPEC });
    const effTimeline = applyControlsToQuery(timelineQuery, state, { spec: PAGE_SPEC });
    expect(effRows.time).toEqual({ range: "7d" });
    expect(effLogs.time).toEqual({ range: "7d" });
    expect(effTimeline.time).toEqual({ range: "7d" });
    expect("compare" in effRows.time).toBe(false);
    expect("compare" in effLogs.time).toBe(false);
    expect("compare" in effTimeline.time).toBe(false);
  });

  it("omits compare property completely when comparison is disabled", () => {
    const state = createInitialControlState(PAGE_SPEC);
    const withBaseCompare: SeriesQuery = {
      ...seriesQuery,
      time: { range: "7d", interval: "1h", compare: "previous_period" },
    };
    const effective = applyControlsToQuery(withBaseCompare, state, { spec: PAGE_SPEC });
    expect(effective.time).toEqual({ range: "30d", interval: "1h" });
    expect(Object.hasOwn(effective.time, "compare")).toBe(false);
  });

  it("deduplicates identical scope filters and never leaks FieldId filters to project or logs queries", () => {
    const state = {
      ...createInitialControlState(PAGE_SPEC),
      scope: { env: ["production"], service: ["checkout", "billing"], release: [] },
      fieldFilters: {
        [FLD_PLAN]: { field: FLD_PLAN, op: "eq" as const, value: "enterprise" },
      },
    };

    const effScalar = applyControlsToQuery(scalarQuery, state, { spec: PAGE_SPEC });
    // Base already had env = production, so it appears once; service is sorted deterministically.
    expect(effScalar.filters).toEqual([
      { field: "env", op: "eq", value: "production" },
      { field: "service", op: "in", value: ["billing", "checkout"] },
      { field: FLD_PLAN, op: "eq", value: "enterprise" },
    ]);

    const effProjectScalar = applyControlsToQuery(projectScalarQuery, state, { spec: PAGE_SPEC });
    expect(effProjectScalar.filters).toEqual([
      { field: "env", op: "eq", value: "production" },
      { field: "service", op: "in", value: ["billing", "checkout"] },
    ]);

    const effLogs = applyControlsToQuery(logsQuery, state, { spec: PAGE_SPEC });
    expect(effLogs.filters).toEqual([
      { field: "severity", op: "gte", value: 17 },
      { field: "env", op: "eq", value: "production" },
      { field: "service", op: "in", value: ["billing", "checkout"] },
    ]);
  });

  it("respects event_types and applicableFields scoping for field filters", () => {
    const state = {
      ...createInitialControlState(PAGE_SPEC),
      fieldFilters: {
        [FLD_PLAN]: { field: FLD_PLAN, op: "eq" as const, value: "pro" },
        [FLD_REGION]: { field: FLD_REGION, op: "eq" as const, value: "us-east" },
      },
    };
    const otherEventQuery: ScalarQuery = {
      kind: "scalar",
      source: { event: EVT_CHECKOUT_STARTED },
      measures: [{ name: "starts", agg: "count" }],
    };

    // FLD_PLAN is scoped to EVT_ORDER_PAID in PAGE_SPEC, so EVT_CHECKOUT_STARTED skips it.
    const effOther = applyControlsToQuery(otherEventQuery, state, { spec: PAGE_SPEC });
    expect(effOther.filters).toEqual([
      { field: "env", op: "eq", value: "production" },
      { field: FLD_REGION, op: "eq", value: "us-east" },
    ]);

    // applicableFields further constrains to declared fields on the item.
    const effConstrained = applyControlsToQuery(scalarQuery, state, {
      spec: PAGE_SPEC,
      applicableFields: [FLD_PLAN],
    });
    expect(effConstrained.filters).toEqual([
      { field: "env", op: "eq", value: "production" },
      { field: FLD_PLAN, op: "eq", value: "pro" },
    ]);
  });

  it("updates breakdown group_by and sort.by deterministically and swaps axes on 2D collisions", () => {
    const state = {
      ...createInitialControlState(PAGE_SPEC),
      groupBy: { breakdown_dim: "service" as const },
    };

    const targeted = applyControlsToQuery(breakdownQuery, state, {
      itemId: "itm_01JDA0V7Q2",
      spec: PAGE_SPEC,
    });
    expect(targeted.group_by).toEqual(["service"]);
    expect(targeted.sort).toEqual({ by: "service", direction: "asc" });

    // Untargeted item keeps its original group_by.
    const untargeted = applyControlsToQuery(breakdownQuery, state, {
      itemId: "itm_01JDA0V7Q9",
      spec: PAGE_SPEC,
    });
    expect(untargeted.group_by).toEqual([FLD_PLAN]);

    // 2D breakdown swaps [FLD_PLAN, "service"] -> ["service", FLD_PLAN] to preserve uniqueItems.
    const swapped = applyControlsToQuery(heatmapBreakdownQuery, state, {
      itemId: "itm_01JDA0V7Q2",
      spec: PAGE_SPEC,
    });
    expect(swapped.group_by).toEqual(["service", FLD_PLAN]);
  });

  it("rejects unlisted group_switch values and never puts a FieldId on project-scoped group_by", () => {
    const projectBreakdown: BreakdownQuery = {
      kind: "breakdown",
      source: { scope: "project" },
      measures: [{ name: "logs", agg: "count" }],
      group_by: ["service"],
      time: { range: "24h" },
    };

    // Unlisted dimension ("release") is ignored.
    const unlistedState = {
      ...createInitialControlState(PAGE_SPEC),
      groupBy: { breakdown_dim: "release" as const },
    };
    expect(
      applyControlsToQuery(breakdownQuery, unlistedState, {
        itemId: "itm_01JDA0V7Q2",
        spec: PAGE_SPEC,
      }).group_by,
    ).toEqual([FLD_PLAN]);

    // Project-scoped breakdown ignores FieldId selection (FLD_PLAN) but accepts builtin "env".
    const fieldState = {
      ...createInitialControlState(PAGE_SPEC),
      groupBy: { breakdown_dim: FLD_PLAN },
    };
    expect(
      applyControlsToQuery(projectBreakdown, fieldState, {
        itemId: "itm_01JDA0V7Q2",
        spec: PAGE_SPEC,
      }).group_by,
    ).toEqual(["service"]);

    const envState = {
      ...createInitialControlState(PAGE_SPEC),
      groupBy: { breakdown_dim: "env" as const },
    };
    expect(
      applyControlsToQuery(projectBreakdown, envState, {
        itemId: "itm_01JDA0V7Q2",
        spec: PAGE_SPEC,
      }).group_by,
    ).toEqual(["env"]);
  });
});

describe("deriveEffectiveItemRequests and deterministic request keys", () => {
  const items: readonly PageItemBinding[] = [
    {
      id: "itm_01JDA0V7Q1",
      primitive: "metric_tile",
      query: {
        kind: "scalar",
        source: { event: EVT_ORDER_PAID },
        measures: [{ name: "revenue", agg: "sum", field: FLD_AMOUNT }],
        time: { range: "24h" },
      },
      applicableFields: [FLD_PLAN, FLD_AMOUNT],
    },
    {
      id: "itm_01JDA0V7Q2",
      primitive: "bar",
      query: {
        kind: "breakdown",
        source: { event: EVT_ORDER_PAID },
        measures: [{ name: "revenue", agg: "sum", field: FLD_AMOUNT }],
        group_by: [FLD_PLAN],
        time: { range: "24h" },
      },
      applicableFields: [FLD_PLAN, FLD_AMOUNT],
    },
    {
      id: "itm_01JDA0V7Q4",
      primitive: "log_stream",
      query: {
        kind: "logs",
        source: { scope: "project" },
        filters: [{ field: "severity", op: "gte", value: 17 }],
        time: { range: "24h" },
      },
    },
    {
      id: "itm_01JDA0V7Q5",
      primitive: "note",
      bindings: {
        orders_total: {
          query: {
            kind: "scalar",
            source: { event: EVT_ORDER_PAID },
            measures: [{ name: "orders", agg: "count" }],
            time: { range: "24h" },
          },
          applicableFields: [FLD_PLAN],
        },
      },
    },
    {
      id: "itm_01JDA0V7Q6",
      primitive: "alert_list",
    },
  ];

  it("emits requests for every query-backed item including note bindings, and skips alert_list", () => {
    const state = createInitialControlState(PAGE_SPEC);
    const requests = deriveEffectiveItemRequests(items, state, { spec: PAGE_SPEC });
    expect(requests.map((req) => req.requestId)).toEqual([
      "itm_01JDA0V7Q1",
      "itm_01JDA0V7Q2",
      "itm_01JDA0V7Q4",
      "itm_01JDA0V7Q5:orders_total",
    ]);
  });

  it("changes requestKey on every query-backed item when time range changes", () => {
    const initial = createInitialControlState(PAGE_SPEC);
    const updated = withTimeSelection(initial, { kind: "relative", range: "7d" });

    const before = deriveEffectiveItemRequests(items, initial, { spec: PAGE_SPEC });
    const after = deriveEffectiveItemRequests(items, updated, { spec: PAGE_SPEC });

    expect(after.length).toBe(before.length);
    for (let i = 0; i < before.length; i += 1) {
      expect(after[i]!.requestKey).not.toBe(before[i]!.requestKey);
    }
  });

  it("leaves project-scoped log_stream requestKey unchanged when a field_filter or compare changes", () => {
    const initial = createInitialControlState(PAGE_SPEC);
    const withFieldAndCompare = withFieldFilter(withToggledCompare(initial), {
      field: FLD_PLAN,
      op: "eq",
      value: "enterprise",
    });

    const before = deriveEffectiveItemRequests(items, initial, { spec: PAGE_SPEC });
    const after = deriveEffectiveItemRequests(items, withFieldAndCompare, { spec: PAGE_SPEC });

    const beforeLogs = before.find((r) => r.itemId === "itm_01JDA0V7Q4")!;
    const afterLogs = after.find((r) => r.itemId === "itm_01JDA0V7Q4")!;
    expect(afterLogs.requestKey).toBe(beforeLogs.requestKey);

    const beforeTile = before.find((r) => r.itemId === "itm_01JDA0V7Q1")!;
    const afterTile = after.find((r) => r.itemId === "itm_01JDA0V7Q1")!;
    expect(afterTile.requestKey).not.toBe(beforeTile.requestKey);
  });

  it("produces identical canonical request keys independent of input filter ordering", () => {
    const a = queryRequestKey({
      kind: "scalar",
      source: { event: EVT_ORDER_PAID },
      measures: [{ name: "orders", agg: "count" }],
      time: { range: "7d", compare: "previous_period" },
    });
    const b = queryRequestKey({
      time: { compare: "previous_period", range: "7d" },
      measures: [{ agg: "count", name: "orders" }],
      source: { event: EVT_ORDER_PAID },
      kind: "scalar",
    });
    expect(a).toBe(b);
  });
});

describe("pure page control state transitions", () => {
  it("updates time, compare, scope, field filters, grouping, and detects modifications from defaults", () => {
    const defaults = createInitialControlState(PAGE_SPEC);
    expect(isStateModifiedFromDefaults(defaults, defaults)).toBe(false);
    expect(summarizeActiveFilters(defaults, { spec: PAGE_SPEC })).toBe("env = production");

    let state = withTimeSelection(defaults, { kind: "relative", range: "7d" });
    state = withToggledCompare(state);
    state = withToggledScopeValue(state, "service", "checkout");
    state = withFieldFilter(state, { field: FLD_PLAN, op: "eq", value: "enterprise" });
    state = withGroupBy(state, "breakdown_dim", "service");

    expect(isStateModifiedFromDefaults(state, defaults)).toBe(true);
    expect(state).toEqual({
      time: { selection: { kind: "relative", range: "7d" }, compare: true },
      scope: { env: ["production"], service: ["checkout"], release: [] },
      fieldFilters: { [FLD_PLAN]: { field: FLD_PLAN, op: "eq", value: "enterprise" } },
      groupBy: { breakdown_dim: "service" },
    });
    expect(summarizeActiveFilters(state, { spec: PAGE_SPEC })).toBe(
      "env = production, service = checkout, Plan = enterprise",
    );

    // Clearing scope and field filters works deterministically.
    const cleared = withoutFieldFilter(withoutScopeField(state, "service"), FLD_PLAN);
    expect(cleared.scope.service).toEqual([]);
    expect(cleared.fieldFilters).toEqual({});

    // Reversed absolute range is ignored safely.
    const rejected = withTimeSelection(state, {
      kind: "absolute",
      from: "2026-11-10T00:00:00Z",
      until: "2026-11-01T00:00:00Z",
    });
    expect(rejected.time.selection).toEqual(state.time.selection);
  });
});
