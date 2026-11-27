import { For } from "solid-js";
import { render } from "@solidjs/web";
import type { LogLine } from "../../../src/api/logs.ts";
import {
  createPageControls,
  createPageQueryRunner,
  FilterBar,
  GroupSwitchControl,
  PageControlsProvider,
  type BreakdownQuery,
  type ControlSuggestions,
  type EffectiveItemRequest,
  type EventFilter,
  type FilterBarSpec,
  type GroupSwitchControlSpec,
  type LogIrFilter,
  type PageItemBinding,
  type QueryIr,
  type RelativeDuration,
  type TimeRangeSpec,
} from "../../../src/dashboard/controls/index.ts";
import { AlertList, type Incident } from "../../../src/dashboard/primitives/alert_list/alert-list.tsx";
import { Bar, type BarData, type BarState } from "../../../src/dashboard/primitives/bar/bar.tsx";
import { LogStream, type LogStreamState } from "../../../src/dashboard/primitives/log_stream/log-stream.tsx";
import {
  MetricTile,
  type MetricResult,
  type MetricTileState,
} from "../../../src/dashboard/primitives/metric_tile/metric_tile.tsx";
import { Note, type NoteState } from "../../../src/dashboard/primitives/note/note.tsx";
import { Table, type TableColumn, type TableState } from "../../../src/dashboard/primitives/table/table.tsx";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const EVT_ORDER_PAID = "evt_01JD8Q2KZZ" as const;
const FLD_AMOUNT = "fld_01JD8Q2M9B" as const;
const FLD_PLAN = "fld_01JD8Q2M9F" as const;

const FIXED_NOW_MS = Date.parse("2026-11-26T18:00:00Z");
const MINUTE_MS = 60_000;
const HOUR_MS = 3_600_000;
const DAY_MS = 86_400_000;
const NS_PER_MS = 1_000_000n;

type OrderRecord = {
  readonly tsMs: number;
  readonly env: string;
  readonly service: string;
  readonly release: string;
  readonly severity: number;
  readonly plan: string;
  readonly amountUsd: number;
};

// Deterministic synthetic order.paid records spanning 15m -> 60d (including previous periods).
const ORDER_RECORDS: readonly OrderRecord[] = [
  // Within 15m
  { tsMs: FIXED_NOW_MS - 5 * MINUTE_MS, env: "production", service: "checkout", release: "2026.11.26", severity: 9, plan: "enterprise", amountUsd: 1200 },
  { tsMs: FIXED_NOW_MS - 10 * MINUTE_MS, env: "production", service: "billing", release: "2026.11.26", severity: 9, plan: "pro", amountUsd: 400 },
  // Within 1h (and previous 15m)
  { tsMs: FIXED_NOW_MS - 20 * MINUTE_MS, env: "production", service: "checkout", release: "2026.11.26", severity: 9, plan: "enterprise", amountUsd: 900 },
  { tsMs: FIXED_NOW_MS - 45 * MINUTE_MS, env: "production", service: "checkout", release: "2026.11.26", severity: 9, plan: "starter", amountUsd: 150 },
  // Within 6h
  { tsMs: FIXED_NOW_MS - 3 * HOUR_MS, env: "production", service: "billing", release: "2026.11.26", severity: 9, plan: "enterprise", amountUsd: 2400 },
  { tsMs: FIXED_NOW_MS - 4 * HOUR_MS, env: "production", service: "auth", release: "2026.11.25", severity: 9, plan: "pro", amountUsd: 600 },
  // Within 24h
  { tsMs: FIXED_NOW_MS - 12 * HOUR_MS, env: "production", service: "checkout", release: "2026.11.25", severity: 9, plan: "enterprise", amountUsd: 3200 },
  { tsMs: FIXED_NOW_MS - 18 * HOUR_MS, env: "production", service: "billing", release: "2026.11.25", severity: 9, plan: "pro", amountUsd: 850 },
  { tsMs: FIXED_NOW_MS - 20 * HOUR_MS, env: "staging", service: "checkout", release: "2026.11.26", severity: 9, plan: "starter", amountUsd: 100 },
  // Previous 24h (24h..48h ago) + within 7d
  { tsMs: FIXED_NOW_MS - 30 * HOUR_MS, env: "production", service: "checkout", release: "2026.11.25", severity: 9, plan: "enterprise", amountUsd: 4100 },
  { tsMs: FIXED_NOW_MS - 36 * HOUR_MS, env: "production", service: "billing", release: "2026.11.25", severity: 9, plan: "pro", amountUsd: 1400 },
  { tsMs: FIXED_NOW_MS - 4 * DAY_MS, env: "production", service: "checkout", release: "2026.11.25", severity: 9, plan: "enterprise", amountUsd: 5800 },
  { tsMs: FIXED_NOW_MS - 5 * DAY_MS, env: "production", service: "auth", release: "2026.11.25", severity: 9, plan: "starter", amountUsd: 750 },
  { tsMs: FIXED_NOW_MS - 6 * DAY_MS, env: "staging", service: "billing", release: "2026.11.25", severity: 9, plan: "pro", amountUsd: 300 },
  // Previous 7d (7d..14d ago) + within 30d
  { tsMs: FIXED_NOW_MS - 10 * DAY_MS, env: "production", service: "checkout", release: "2026.11.25", severity: 9, plan: "enterprise", amountUsd: 9500 },
  { tsMs: FIXED_NOW_MS - 12 * DAY_MS, env: "production", service: "billing", release: "2026.11.25", severity: 9, plan: "pro", amountUsd: 2700 },
  { tsMs: FIXED_NOW_MS - 20 * DAY_MS, env: "production", service: "checkout", release: "2026.11.25", severity: 9, plan: "enterprise", amountUsd: 11200 },
  // Previous 30d (30d..60d ago)
  { tsMs: FIXED_NOW_MS - 40 * DAY_MS, env: "production", service: "checkout", release: "2026.11.25", severity: 9, plan: "enterprise", amountUsd: 18000 },
];

const LOG_RECORDS: readonly LogLine[] = [
  {
    tsNs: BigInt(FIXED_NOW_MS - 8 * MINUTE_MS) * NS_PER_MS,
    recSeq: 101n,
    env: "production",
    service: "checkout",
    release: "2026.11.26",
    severity: 17,
    templateId: "4001",
    eventId: "1",
    body: "Payment gateway retry succeeded on attempt 2",
  },
  {
    tsNs: BigInt(FIXED_NOW_MS - 40 * MINUTE_MS) * NS_PER_MS,
    recSeq: 102n,
    env: "production",
    service: "billing",
    release: "2026.11.26",
    severity: 17,
    templateId: "4002",
    eventId: "2",
    body: "Invoice webhook timed out waiting for upstream",
  },
  {
    tsNs: BigInt(FIXED_NOW_MS - 5 * HOUR_MS) * NS_PER_MS,
    recSeq: 103n,
    env: "production",
    service: "auth",
    release: "2026.11.25",
    severity: 21,
    templateId: "4003",
    eventId: "3",
    body: "Session signing key rotation fallback triggered",
  },
  {
    tsNs: BigInt(FIXED_NOW_MS - 16 * HOUR_MS) * NS_PER_MS,
    recSeq: 104n,
    env: "staging",
    service: "checkout",
    release: "2026.11.26",
    severity: 17,
    templateId: "4001",
    eventId: "4",
    body: "Staging checkout sandbox card declined",
  },
  {
    tsNs: BigInt(FIXED_NOW_MS - 3 * DAY_MS) * NS_PER_MS,
    recSeq: 105n,
    env: "production",
    service: "checkout",
    release: "2026.11.25",
    severity: 17,
    templateId: "4004",
    eventId: "5",
    body: "Card network 3DS challenge exceeded 5s budget",
  },
  {
    tsNs: BigInt(FIXED_NOW_MS - 14 * DAY_MS) * NS_PER_MS,
    recSeq: 106n,
    env: "production",
    service: "billing",
    release: "2026.11.25",
    severity: 17,
    templateId: "4005",
    eventId: "6",
    body: "Subscription renewal batch retried 4 invoices",
  },
];

const STATIC_INCIDENTS: readonly Incident[] = [
  {
    id: "inc_01",
    ruleId: "alr_01JDB2K8P0",
    ruleName: "Checkout error rate > 1%",
    state: "firing",
    openedAt: FIXED_NOW_MS - 18 * MINUTE_MS,
  },
  {
    id: "inc_02",
    ruleId: "alr_01JDB2K8P1",
    ruleName: "Billing webhook latency p95",
    state: "acknowledged",
    openedAt: FIXED_NOW_MS - 52 * MINUTE_MS,
  },
];

const FILTER_BAR_SPEC: FilterBarSpec = {
  controls: [
    { primitive: "time_range", default: "24h", default_compare: false, allow_compare: true },
    { primitive: "scope_filter", default: { env: "production" } },
    {
      primitive: "field_filter",
      field: FLD_PLAN,
      label: "Plan",
      value_type: "string",
      event_types: [EVT_ORDER_PAID],
    },
    {
      primitive: "group_switch",
      id: "bar_group",
      label: "Bar breakdown",
      allowed: [
        { value: FLD_PLAN, label: "Plan" },
        { value: "service", label: "Service" },
        { value: "env", label: "Environment" },
      ],
      default: FLD_PLAN,
      target_items: ["itm_01JDA0V7Q2"],
    },
  ],
};

const TABLE_GROUP_SWITCH_SPEC: GroupSwitchControlSpec = {
  primitive: "group_switch",
  id: "table_group",
  label: "Table rows by",
  allowed: [
    { value: "service", label: "Service" },
    { value: FLD_PLAN, label: "Plan" },
    { value: "release", label: "Release" },
  ],
  default: "service",
  target_items: ["itm_01JDA0V7Q3"],
};

const OBSERVED_SUGGESTIONS: ControlSuggestions = {
  scope: {
    env: ["production", "staging"],
    service: ["checkout", "billing", "auth"],
    release: ["2026.11.26", "2026.11.25"],
  },
  fields: {
    [FLD_PLAN]: ["enterprise", "pro", "starter"],
  },
};

const PAGE_ITEMS: readonly PageItemBinding[] = [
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
    id: "itm_01JDA0V7Q3",
    primitive: "table",
    query: {
      kind: "breakdown",
      source: { event: EVT_ORDER_PAID },
      measures: [
        { name: "orders", agg: "count" },
        { name: "revenue", agg: "sum", field: FLD_AMOUNT },
      ],
      group_by: ["service"],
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
      limit: 50,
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

function durationMs(range: RelativeDuration): number {
  const unit = range.slice(-1);
  const amount = Number(range.slice(0, -1));
  switch (unit) {
    case "s": return amount * 1_000;
    case "m": return amount * MINUTE_MS;
    case "h": return amount * HOUR_MS;
    case "d": return amount * DAY_MS;
    case "w": return amount * 7 * DAY_MS;
    default: return DAY_MS;
  }
}

function resolveWindow(time: TimeRangeSpec | undefined): { fromMs: number; untilMs: number } {
  if (!time) return { fromMs: FIXED_NOW_MS - DAY_MS, untilMs: FIXED_NOW_MS };
  if ("range" in time) {
    return { fromMs: FIXED_NOW_MS - durationMs(time.range), untilMs: FIXED_NOW_MS };
  }
  if ("from" in time) {
    return { fromMs: Date.parse(time.from), untilMs: Date.parse(time.until) };
  }
  return {
    fromMs: Number(BigInt(time.from_ns) / NS_PER_MS),
    untilMs: Number(BigInt(time.until_ns) / NS_PER_MS),
  };
}

function matchesFilter(
  getValue: (field: string) => string | number | boolean | undefined,
  filter: EventFilter | LogIrFilter,
): boolean {
  const actual = getValue(filter.field);
  switch (filter.op) {
    case "eq":
      return actual === filter.value;
    case "ne":
      return actual !== filter.value;
    case "in":
      return (filter.value as readonly unknown[]).includes(actual);
    case "contains":
      return typeof actual === "string" && actual.includes(String(filter.value));
    case "gt":
      return typeof actual === "number" && typeof filter.value === "number" && actual > filter.value;
    case "gte":
      return typeof actual === "number" && typeof filter.value === "number" && actual >= filter.value;
    case "lt":
      return typeof actual === "number" && typeof filter.value === "number" && actual < filter.value;
    case "lte":
      return typeof actual === "number" && typeof filter.value === "number" && actual <= filter.value;
    case "exists": {
      const present = actual !== undefined && actual !== "";
      return filter.value === false ? !present : present;
    }
  }
}

function orderValue(record: OrderRecord, field: string): string | number | undefined {
  switch (field) {
    case "env": return record.env;
    case "service": return record.service;
    case "release": return record.release;
    case "severity": return record.severity;
    case FLD_PLAN: return record.plan;
    case FLD_AMOUNT: return record.amountUsd;
    default: return undefined;
  }
}

function logValue(line: LogLine, field: string): string | number | undefined {
  switch (field) {
    case "env": return line.env;
    case "service": return line.service;
    case "release": return line.release;
    case "severity": return line.severity;
    default: return undefined;
  }
}

type TableSummaryRow = {
  readonly group: string;
  readonly orders: number;
  readonly revenue: number;
};

type StubPayload =
  | { readonly kind: "metric"; readonly value: number; readonly previous: number | null; readonly count: number }
  | { readonly kind: "bar"; readonly data: BarData; readonly groupDimension: string }
  | { readonly kind: "table"; readonly rows: readonly TableSummaryRow[]; readonly groupDimension: string }
  | { readonly kind: "logs"; readonly rows: readonly LogLine[] }
  | { readonly kind: "note_scalar"; readonly value: number; readonly count: number };

function evaluateStubQuery(request: EffectiveItemRequest): StubPayload {
  const query: QueryIr = request.query;

  if (query.kind === "logs") {
    const { fromMs, untilMs } = resolveWindow(query.time);
    const rows = LOG_RECORDS.filter((line) => {
      const tsMs = Number(line.tsNs / NS_PER_MS);
      if (tsMs < fromMs || tsMs >= untilMs) return false;
      return (query.filters ?? []).every((filter) => matchesFilter((f) => logValue(line, f), filter));
    });
    return { kind: "logs", rows };
  }

  const { fromMs, untilMs } = resolveWindow(query.time);
  const filters = (query.filters ?? []) as readonly EventFilter[];
  const filterOrder = (record: OrderRecord) =>
    filters.every((filter) => matchesFilter((f) => orderValue(record, f), filter));

  const currentRecords = ORDER_RECORDS.filter(
    (record) => record.tsMs >= fromMs && record.tsMs < untilMs && filterOrder(record),
  );

  if (query.kind === "scalar") {
    if (request.primitive === "note") {
      return { kind: "note_scalar", value: currentRecords.length, count: currentRecords.length };
    }
    const revenue = currentRecords.reduce((sum, rec) => sum + rec.amountUsd, 0);
    let previous: number | null = null;
    if (query.time?.compare === "previous_period") {
      const span = untilMs - fromMs;
      const prevRecords = ORDER_RECORDS.filter(
        (record) => record.tsMs >= fromMs - span && record.tsMs < fromMs && filterOrder(record),
      );
      previous = prevRecords.reduce((sum, rec) => sum + rec.amountUsd, 0);
    }
    return { kind: "metric", value: revenue, previous, count: currentRecords.length };
  }

  if (query.kind === "breakdown") {
    const dim = (query as BreakdownQuery).group_by[0] ?? "service";
    const buckets = new Map<string, { orders: number; revenue: number }>();
    for (const record of currentRecords) {
      const key = String(orderValue(record, dim) ?? "unknown");
      const prev = buckets.get(key) ?? { orders: 0, revenue: 0 };
      buckets.set(key, { orders: prev.orders + 1, revenue: prev.revenue + record.amountUsd });
    }
    const sorted = Array.from(buckets.entries()).sort((a, b) => b[1].revenue - a[1].revenue);
    if (request.primitive === "bar") {
      return {
        kind: "bar",
        groupDimension: dim,
        data: {
          items: sorted.map(([label, stats]) => ({ label, value: stats.revenue })),
          other: null,
        },
      };
    }
    return {
      kind: "table",
      groupDimension: dim,
      rows: sorted.map(([group, stats]) => ({ group, orders: stats.orders, revenue: stats.revenue })),
    };
  }

  return { kind: "note_scalar", value: 0, count: 0 };
}

async function stubExecutor(request: EffectiveItemRequest, signal: AbortSignal): Promise<StubPayload> {
  await new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => {
      if (signal.aborted) reject(new DOMException("Aborted", "AbortError"));
      else resolve();
    }, 15);
    signal.addEventListener(
      "abort",
      () => {
        clearTimeout(timer);
        reject(new DOMException("Aborted", "AbortError"));
      },
      { once: true },
    );
  });
  return evaluateStubQuery(request);
}

const DIM_LABELS: Record<string, string> = {
  [FLD_PLAN]: "Plan",
  service: "Service",
  env: "Environment",
  release: "Release",
};

function ControlsFixturePage() {
  const store = createPageControls({
    spec: FILTER_BAR_SPEC,
    suggestions: OBSERVED_SUGGESTIONS,
  });

  const requests = store.effectiveRequestsFor(() => PAGE_ITEMS, { [FLD_PLAN]: "Plan" });
  const runner = createPageQueryRunner({
    requests,
    execute: stubExecutor,
  });

  const metricState = (): MetricTileState => {
    const entry = runner.entryFor("itm_01JDA0V7Q1");
    if (!entry || entry.status === "loading") return { kind: "loading" };
    if (entry.status === "error") return { kind: "error", message: entry.message };
    if (entry.data.kind !== "metric") return { kind: "error", message: "Unexpected payload" };
    if (entry.data.count === 0) return { kind: "empty", filter: entry.request.activeFilterSummary };
    const result: MetricResult = {
      kind: "scalar",
      value: entry.data.value,
      previous:
        entry.data.previous === null
          ? { kind: "unavailable" }
          : { kind: "available", value: entry.data.previous },
    };
    return { kind: "ready", result };
  };

  const barState = (): BarState => {
    const entry = runner.entryFor("itm_01JDA0V7Q2");
    if (!entry || entry.status === "loading") return { kind: "loading" };
    if (entry.status === "error") return { kind: "error", message: entry.message };
    if (entry.data.kind !== "bar") return { kind: "error", message: "Unexpected payload" };
    if (entry.data.data.items.length === 0) return { kind: "empty", filter: entry.request.activeFilterSummary };
    return { kind: "ready", data: entry.data.data };
  };

  const tableGroupDim = (): string => {
    const entry = runner.entryFor("itm_01JDA0V7Q3");
    if (entry && entry.status === "ready" && entry.data.kind === "table") {
      return entry.data.groupDimension;
    }
    return store.state().groupBy.table_group ?? "service";
  };

  const tableColumns = (): readonly TableColumn<TableSummaryRow>[] => [
    { id: "group", label: DIM_LABELS[tableGroupDim()] ?? tableGroupDim(), kind: "text", value: (row) => row.group },
    { id: "orders", label: "Orders", kind: "number", format: "number", value: (row) => row.orders },
    { id: "revenue", label: "Revenue", kind: "number", format: "currency_usd", value: (row) => row.revenue },
  ];

  const tableState = (): TableState<TableSummaryRow> => {
    const entry = runner.entryFor("itm_01JDA0V7Q3");
    if (!entry || entry.status === "loading") return { kind: "loading" };
    if (entry.status === "error") return { kind: "error", message: entry.message };
    if (entry.data.kind !== "table") return { kind: "error", message: "Unexpected payload" };
    if (entry.data.rows.length === 0) {
      return { kind: "empty", reason: `No matching orders for ${entry.request.activeFilterSummary}.` };
    }
    return { kind: "ready", rows: entry.data.rows };
  };

  const logStreamState = (): LogStreamState => {
    const entry = runner.entryFor("itm_01JDA0V7Q4");
    if (!entry || entry.status === "loading") return { kind: "loading" };
    if (entry.status === "error") return { kind: "error", message: entry.message };
    if (entry.data.kind !== "logs") return { kind: "error", message: "Unexpected payload" };
    if (entry.data.rows.length === 0) return { kind: "empty", filter: entry.request.activeFilterSummary };
    return { kind: "ready", rows: entry.data.rows, next: null };
  };

  const noteState = (): NoteState => {
    const entry = runner.entryFor("itm_01JDA0V7Q5:orders_total");
    if (!entry || entry.status === "loading") return { kind: "loading" };
    if (entry.status === "error") return { kind: "error", message: entry.message };
    if (entry.data.kind !== "note_scalar") return { kind: "error", message: "Unexpected payload" };
    if (entry.data.count === 0) return { kind: "empty", filter: entry.request.activeFilterSummary };
    return { kind: "ready", values: { orders_total: entry.data.value } };
  };

  return (
    <PageControlsProvider store={store}>
      <header class="pageHeader">
        <h1>Revenue dashboard</h1>
        <p class="subtitle">
          Five control primitives driving effective Query IR requests across display primitives.
        </p>
      </header>

      <FilterBar now={() => FIXED_NOW_MS} />

      <div class="grid">
        <div class="col4">
          <MetricTile
            title="Paid revenue"
            config={{
              format: "currency_usd",
              compare: store.state().time.compare ? "previous_period" : "none",
              good_direction: "up",
            }}
            state={metricState()}
          />
        </div>

        <div class="col8">
          <Bar
            title="Revenue breakdown"
            orientation="horizontal"
            format="currency_usd"
            state={barState()}
          />
        </div>

        <div class="col6 itemShell">
          <div class="itemToolbar">
            <GroupSwitchControl
              spec={TABLE_GROUP_SWITCH_SPEC}
              switchKey="table_group"
              register={true}
              variant="segmented"
            />
          </div>
          <Table
            label="Order summary"
            columns={tableColumns()}
            state={tableState()}
            sort={{ column: "revenue", direction: "descending" }}
          />
        </div>

        <div class="col6 itemShell">
          <Note
            config={{
              text: "Observed paid orders in window: {{orders_total}}.",
              bindings: [{ name: "orders_total" }],
            }}
            state={noteState()}
          />
          <AlertList
            title="Open alerts"
            config={{ rules: ["alr_01JDB2K8P0", "alr_01JDB2K8P1"], states: ["firing", "acknowledged"] }}
            state={{ kind: "ready", incidents: STATIC_INCIDENTS }}
            project={{ org: "acme", slug: "storefront" }}
            now={FIXED_NOW_MS}
          />
        </div>

        <div class="col12">
          <LogStream
            title="Error logs"
            config={{ columns: ["timestamp", "severity", "service", "env", "body"], live: false }}
            state={logStreamState()}
          />
        </div>
      </div>

      <section class="audit" aria-label="Effective query requests">
        <div class="auditHeader">
          <h2>Effective query requests</h2>
          <span class="subtitle" data-total-executions={runner.history().length}>
            Total executions: {runner.history().length}
          </span>
        </div>
        <div class="auditGrid">
          <For each={requests()}>
            {(req) => {
              const entry = () => runner.entryFor(req.requestId);
              return (
                <article
                  class="auditCard"
                  aria-label={`Request ${req.requestId}`}
                  data-request-id={req.requestId}
                  data-run-count={entry()?.runCount ?? 0}
                  data-status={entry()?.status ?? "idle"}
                >
                  <div class="auditMeta">
                    <strong>
                      {req.requestId} ({req.primitive})
                    </strong>
                    <span>
                      runs: {entry()?.runCount ?? 0} · {entry()?.status ?? "idle"}
                    </span>
                  </div>
                  <pre class="auditCode" data-effective-query={req.requestId}>
                    {JSON.stringify(req.query, null, 2)}
                  </pre>
                </article>
              );
            }}
          </For>
        </div>
      </section>
    </PageControlsProvider>
  );
}

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing controls fixture root");
render(() => <ControlsFixturePage />, root);
