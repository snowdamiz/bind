import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

import { createSignal, Show } from "solid-js";
import { render } from "@solidjs/web";
import { readRevision, type DashboardRevision } from "../../../src/api/dashboard-history.ts";
import {
  DashboardBuilder,
  SPEC_VERSION,
  addSection,
  createMemoryDashboardAdapter,
  type BuilderRegistryCatalog,
  type DashboardBuilderAdapter,
  type DashboardSnapshot,
  type ItemDataResolver,
  type ItemSpec,
  type ResolvedItemRenderData,
} from "../../../src/dashboard/builder/index.ts";
import type { InspectItem, InspectQuerySource } from "../../../src/dashboard/inspect/index.ts";

const FIXED_NOW_MS = Date.parse("2026-11-26T14:25:00Z");
const FIXED_FETCHED_AT = "2026-11-26T14:20:00Z";

const FIXTURE_CATALOG: BuilderRegistryCatalog = {
  events: [
    {
      id: "evt_01JD8Q2KZZ",
      name: "order.paid",
      label: "Order paid",
      fields: [
        { id: "fld_01JD8Q2M9B", name: "amount_usd", label: "Amount (USD)", type: "money" },
        {
          id: "fld_01JD8Q2M9F",
          name: "plan",
          label: "Plan",
          type: "string",
          sampleValues: ["enterprise", "pro", "starter"],
        },
        {
          id: "fld_01JD8Q2M9G",
          name: "region",
          label: "Region",
          type: "string",
          sampleValues: ["us-east", "eu-west", "ap-south"],
        },
        {
          id: "fld_01RETIRED01",
          name: "legacy_sku",
          label: "Legacy SKU",
          type: "string",
          retired: true,
        },
      ],
    },
    {
      id: "evt_01JD8Q2KAA",
      name: "checkout.started",
      label: "Checkout started",
      fields: [
        { id: "fld_01JD8Q2MAA", name: "duration_ms", label: "Duration (ms)", type: "number" },
        {
          id: "fld_01JD8Q2MAB",
          name: "step",
          label: "Step",
          type: "string",
          sampleValues: ["cart", "shipping", "payment"],
        },
      ],
    },
    {
      id: "evt_01JD8Q2KBB",
      name: "api.request",
      label: "API request",
      fields: [
        { id: "fld_01JD8Q2MBA", name: "latency_ms", label: "Latency (ms)", type: "number" },
        {
          id: "fld_01JD8Q2MBB",
          name: "route",
          label: "Route",
          type: "string",
          sampleValues: ["/v1/orders", "/v1/checkout", "/v1/health"],
        },
      ],
    },
  ],
  entities: [
    { ref: "account", label: "Account" },
    { ref: "actor", label: "Actor" },
  ],
  alertRules: [
    { id: "alr_01JDB2K8P0", name: "Checkout error rate > 2%" },
    { id: "alr_01JDB2K8P1", name: "Billing p95 latency > 500ms" },
  ],
  scopeSuggestions: {
    env: ["production", "staging"],
    service: ["checkout", "billing", "storefront"],
    release: ["2.14.0", "2.13.4"],
  },
};

function createSeededSnapshot(): DashboardSnapshot {
  const items: ItemSpec[] = [
    {
      spec_version: 1,
      id: "itm_01JDA0V7Q1",
      primitive: "metric_tile",
      title: "Paid revenue",
      description: "Sum of amount_usd across order.paid events.",
      query: {
        kind: "scalar",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [{ name: "revenue", agg: "sum", field: "fld_01JD8Q2M9B" }],
        time: { range: "24h", compare: "previous_period" },
      },
      config: {
        format: "currency_usd",
        compare: "previous_period",
        good_direction: "up",
        sparkline: false,
      },
      layout: { w: 4, h: 2 },
      ownership: { origin: "agent", pinned: false, user_modified: [] },
      provenance: {
        created_by: "dashboard-agent",
        run: "run_01JDA0TZ11",
        reason: "order.paid carries amount_usd and fires consistently.",
        archetype: "revenue_kpi",
      },
    },
    {
      spec_version: 1,
      id: "itm_01JDA0V7Q2",
      primitive: "timeseries",
      title: "Revenue over time",
      description: "Hourly paid order revenue with deploy annotations.",
      query: {
        kind: "series",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [{ name: "revenue", agg: "sum", field: "fld_01JD8Q2M9B" }],
        group_by: [],
        time: { range: "24h", interval: "auto" },
      },
      config: {
        style: "area",
        stack: false,
        y_format: "currency_usd",
        annotations: ["deploys"],
      },
      link: { to: "logs", filters_from: ["time", "scope"] },
      layout: { w: 8, h: 4 },
      ownership: { origin: "agent", pinned: true, user_modified: [] },
      provenance: {
        created_by: "dashboard-agent",
        run: "run_01JDA0TZ11",
        reason: "Primary revenue trend for storefront.",
        archetype: "revenue_over_time",
      },
    },
    {
      spec_version: 1,
      id: "itm_01JDA0V7Q3",
      primitive: "bar",
      title: "Revenue by plan",
      query: {
        kind: "breakdown",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [{ name: "revenue", agg: "sum", field: "fld_01JD8Q2M9B" }],
        group_by: ["fld_01JD8Q2M9F"],
        limit: 8,
        other_bucket: true,
        time: { range: "24h" },
      },
      config: {
        orientation: "horizontal",
        limit: 8,
        other_bucket: true,
        format: "currency_usd",
        show_share: false,
      },
      layout: { w: 6, h: 4 },
      ownership: { origin: "agent", pinned: false, user_modified: [] },
      provenance: {
        created_by: "dashboard-agent",
        run: "run_01JDA0TZ11",
        reason: "Plan is the highest-signal revenue breakdown dimension.",
      },
    },
    {
      spec_version: 1,
      id: "itm_01JDA0V7Q4",
      primitive: "note",
      title: "Window summary",
      config: {
        text: "Observed paid orders in selected window: {{total}}.",
        bindings: {
          total: {
            query: {
              kind: "scalar",
              source: { event: "evt_01JD8Q2KZZ" },
              measures: [{ name: "total", agg: "count" }],
              time: { range: "24h" },
            },
            measure: "total",
            format: "number",
          },
        },
      },
      layout: { w: 6, h: 2 },
      ownership: { origin: "user", pinned: false, user_modified: [] },
      provenance: { created_by: "user" },
    },
    {
      spec_version: 1,
      id: "itm_01JDA0V7Q5",
      primitive: "alert_list",
      title: "Open checkout incidents",
      config: {
        rules: ["alr_01JDB2K8P0", "alr_01JDB2K8P1"],
        states: ["firing", "acknowledged"],
      },
      layout: { w: 12, h: 3 },
      ownership: { origin: "system", pinned: false, user_modified: [] },
      provenance: { created_by: "system", reason: "Starter alert visibility." },
    },
  ];

  return {
    spec_version: SPEC_VERSION,
    pages: [
      {
        id: "pg_01JDA0V001",
        title: "Revenue",
        icon: "currency",
        order: 0,
        filter_bar: {
          controls: [
            { primitive: "time_range", default: "24h", allow_compare: true },
            { primitive: "scope_filter", default: { env: "production" } },
            {
              primitive: "field_filter",
              field: "fld_01JD8Q2M9F",
              label: "Plan",
              value_type: "string",
              event_types: ["evt_01JD8Q2KZZ"],
            },
          ],
        },
        sections: [
          {
            id: "sec_overview",
            title: "Overview",
            items: ["itm_01JDA0V7Q1", "itm_01JDA0V7Q2"],
          },
          {
            id: "sec_breakdown",
            title: "By plan",
            items: ["itm_01JDA0V7Q3", "itm_01JDA0V7Q4"],
          },
        ],
        ownership: { origin: "agent", pinned: false, user_modified: [] },
      },
      {
        id: "pg_01JDA0V002",
        title: "Reliability",
        icon: "alert",
        order: 1,
        filter_bar: {
          controls: [
            { primitive: "time_range", default: "6h", allow_compare: true },
            { primitive: "scope_filter", default: { env: "production" } },
          ],
        },
        sections: [
          {
            id: "sec_incidents",
            title: "Incidents",
            items: ["itm_01JDA0V7Q5"],
          },
        ],
        ownership: { origin: "agent", pinned: false, user_modified: [] },
      },
    ],
    items,
  };
}

function rangeMultiplier(range: string): number {
  switch (range) {
    case "15m":
      return 0.15;
    case "1h":
      return 0.35;
    case "6h":
      return 0.65;
    case "24h":
      return 1;
    case "7d":
      return 3.4;
    case "30d":
      return 9.2;
    case "90d":
      return 21.5;
    default:
      return 1;
  }
}

function buildInspectForItem(
  item: ItemSpec,
  effectiveQuery: unknown,
  scale: number,
): InspectItem {
  let query: InspectQuerySource;
  if (item.primitive === "alert_list") {
    query = {
      kind: "alert_rules",
      rules: item.config.rules ?? [],
      states: item.config.states ?? ["firing", "acknowledged"],
    };
  } else if (item.primitive === "note") {
    query = {
      kind: "bindings",
      bindings: item.config.bindings
        ? Object.fromEntries(
            Object.entries(item.config.bindings).map(([k, b]) => [
              k,
              { query: b.query as unknown as Record<string, unknown>, measure: b.measure, format: b.format },
            ]),
          )
        : {},
    };
  } else {
    query = { kind: "ir", ir: (effectiveQuery ?? item.query) as Record<string, unknown> };
  }

  const sampleRows = Array.from({ length: 10 }, (_, i) => ({
    ts: `2026-11-26T${String(13 - Math.floor(i / 2)).padStart(2, "0")}:${i % 2 === 0 ? "30" : "00"}:00Z`,
    service: i % 2 === 0 ? "checkout" : "billing",
    plan: i % 3 === 0 ? "enterprise" : i % 3 === 1 ? "pro" : "starter",
    amount_usd: Math.round((420 + i * 75) * scale),
  }));

  return {
    id: item.id,
    title: item.title,
    ...(item.description ? { description: item.description } : {}),
    primitive: item.primitive,
    query,
    compiledSql: `SELECT toStartOfHour(ts) AS bucket, sum(amount_usd) AS value\nFROM events\nWHERE project_id = 42 AND event_type = 'order.paid'\nGROUP BY bucket\nORDER BY bucket ASC\nLIMIT 10000`,
    sampleRows,
    ownership: item.ownership,
    ...(item.provenance ? { provenance: item.provenance } : {}),
    freshness: {
      fetchedAt: FIXED_FETCHED_AT,
      cacheState: "cached",
      durationMs: 38,
      rowCount: Math.round(1420 * scale),
    },
    ...(item.link ? { link: item.link } : {}),
  };
}

const resolveFixtureItemData: ItemDataResolver = ({ item, effectiveQuery, controlState }) => {
  const range =
    controlState.time.selection.kind === "relative" ? controlState.time.selection.range : "24h";
  let scale = rangeMultiplier(range);
  if (controlState.scope.env.includes("staging") && !controlState.scope.env.includes("production")) {
    scale *= 0.22;
  }
  if (controlState.scope.service.length === 1) {
    scale *= 0.55;
  }
  if (Object.keys(controlState.fieldFilters).length > 0) {
    scale *= 0.48;
  }

  const inspect = buildInspectForItem(item, effectiveQuery, scale);
  const baseData: ResolvedItemRenderData = { inspect };

  switch (item.primitive) {
    case "metric_tile": {
      const value = Math.round(18_420 * scale);
      const prev = Math.round(15_900 * scale);
      const result =
        item.query.kind === "series"
          ? {
              kind: "series" as const,
              value,
              previous: { kind: "available" as const, value: prev },
              points: [
                { label: "08:00", value: Math.round(2100 * scale) },
                { label: "10:00", value: Math.round(2800 * scale) },
                { label: "12:00", value: Math.round(3500 * scale) },
                { label: "14:00", value: Math.round(4100 * scale) },
              ],
            }
          : {
              kind: "scalar" as const,
              value,
              previous: { kind: "available" as const, value: prev },
            };
      return { ...baseData, metric_tile: { kind: "ready", result } };
    }
    case "timeseries":
      return {
        ...baseData,
        timeseries: {
          kind: "ready",
          data: {
            series: [
              {
                id: item.id,
                name: item.title,
                points: [
                  { timestamp: "2026-11-26T08:00:00Z", value: Math.round(2200 * scale) },
                  { timestamp: "2026-11-26T10:00:00Z", value: Math.round(3150 * scale) },
                  { timestamp: "2026-11-26T12:00:00Z", value: Math.round(4050 * scale) },
                  { timestamp: "2026-11-26T14:00:00Z", value: Math.round(4820 * scale) },
                ],
              },
            ],
            annotations: [
              { id: "ann_deploy_1", timestamp: "2026-11-26T11:30:00Z", kind: "deploys", label: "v2.14.0" },
            ],
          },
        },
      };
    case "bar":
      return {
        ...baseData,
        bar: {
          kind: "ready",
          data: {
            items: [
              { label: "enterprise", value: Math.round(9800 * scale) },
              { label: "pro", value: Math.round(6200 * scale) },
              { label: "starter", value: Math.round(2420 * scale) },
            ],
            other: item.config.other_bucket ? { value: Math.round(410 * scale) } : null,
          },
        },
      };
    case "funnel":
      return {
        ...baseData,
        funnel: {
          kind: "ready",
          data: {
            kind: "total",
            steps: [
              { label: "Checkout started", count: Math.round(1200 * scale) },
              { label: "Order paid", count: Math.round(740 * scale) },
            ],
          },
        },
      };
    case "retention":
      return {
        ...baseData,
        retention: {
          kind: "ready",
          cohorts: [
            { label: "Nov 20", values: [1, 0.62, 0.48, 0.41, 0.35, 0.31, 0.28] },
            { label: "Nov 21", values: [1, 0.66, 0.51, 0.44, 0.39, 0.34, null] },
          ],
        },
      };
    case "distribution":
      return {
        ...baseData,
        distribution: {
          kind: "ready",
          data: {
            buckets: [
              { lower: 0, upper: 100, count: Math.round(420 * scale) },
              { lower: 100, upper: 250, count: Math.round(310 * scale) },
              { lower: 250, upper: 500, count: Math.round(120 * scale) },
              { lower: 500, upper: 1000, count: Math.round(35 * scale) },
            ],
            quantiles: [
              { percentile: 50, value: 112 },
              { percentile: 95, value: 390 },
              { percentile: 99, value: 780 },
            ],
          },
        },
      };
    case "heatmap":
      return {
        ...baseData,
        heatmap: {
          kind: "ready",
          data: {
            dimensions: [
              { field: item.config.x, label: item.config.x, values: ["checkout", "billing"] },
              { field: item.config.y, label: item.config.y, values: ["production", "staging"] },
            ],
            rows: [
              { keys: ["checkout", "production"], value: Math.round(420 * scale) },
              { keys: ["billing", "production"], value: Math.round(290 * scale) },
              { keys: ["checkout", "staging"], value: Math.round(64 * scale) },
              { keys: ["billing", "staging"], value: Math.round(41 * scale) },
            ],
          },
        },
      };
    case "table":
      return {
        ...baseData,
        table: {
          state: {
            kind: "ready",
            rows: [
              {
                [item.config.columns[0]?.key ?? "service"]: "checkout",
                [item.config.columns[1]?.key ?? "total"]: Math.round(640 * scale),
                ts: FIXED_FETCHED_AT,
                service: "checkout",
                total: Math.round(640 * scale),
              },
              {
                [item.config.columns[0]?.key ?? "service"]: "billing",
                [item.config.columns[1]?.key ?? "total"]: Math.round(410 * scale),
                ts: FIXED_FETCHED_AT,
                service: "billing",
                total: Math.round(410 * scale),
              },
            ],
          },
        },
      };
    case "log_stream":
      return {
        ...baseData,
        log_stream: {
          kind: "ready",
          rows: [
            {
              tsNs: BigInt("1764166800000000000"),
              recSeq: BigInt("9007199254740993"),
              env: "production",
              service: "checkout",
              release: "2.14.0",
              severity: 9,
              templateId: "9007199254740995",
              eventId: "1001",
              body: "order.paid processed amount_usd=249 plan=pro",
            },
            {
              tsNs: BigInt("1764166740000000000"),
              recSeq: BigInt("9007199254740992"),
              env: "production",
              service: "billing",
              release: "2.14.0",
              severity: 17,
              templateId: "9007199254740996",
              eventId: "1002",
              body: "payment gateway timeout retrying attempt=2",
            },
          ],
          next: null,
        },
      };
    case "entity_list":
      return {
        ...baseData,
        entity_list: {
          kind: "ready",
          rows: [
            {
              id: "acct_acme",
              rank: 1,
              measures: { [item.config.columns[0]?.key ?? "events"]: Math.round(4800 * scale) },
            },
            {
              id: "acct_globex",
              rank: 2,
              measures: { [item.config.columns[0]?.key ?? "events"]: Math.round(3150 * scale) },
            },
          ],
        },
      };
    case "entity_timeline":
      return {
        ...baseData,
        entity_timeline: {
          kind: "ready",
          events: [
            {
              id: "ev_1",
              eventType: "evt_01JD8Q2KAA",
              timestamp: "2026-11-26T14:10:00Z",
              summary: "Checkout started on plan=enterprise",
            },
            {
              id: "ev_2",
              eventType: "evt_01JD8Q2KZZ",
              timestamp: "2026-11-26T14:12:00Z",
              summary: "Order paid amount_usd=499",
            },
          ],
        },
      };
    case "alert_list":
      return {
        ...baseData,
        alert_list: {
          kind: "ready",
          incidents: [
            {
              id: "inc_01",
              ruleId: "alr_01JDB2K8P0",
              ruleName: "Checkout error rate > 2%",
              state: "firing",
              openedAt: FIXED_NOW_MS - 12 * 60_000,
            },
            {
              id: "inc_02",
              ruleId: "alr_01JDB2K8P1",
              ruleName: "Billing p95 latency > 500ms",
              state: "acknowledged",
              openedAt: FIXED_NOW_MS - 45 * 60_000,
            },
          ],
        },
      };
    case "note":
      return {
        ...baseData,
        note: {
          kind: "ready",
          values: { total: Math.round(142 * scale) },
        },
      };
  }
};

type SaveFaultMode = "normal" | "server_error" | "validation_error";

function BuilderFixtureApp() {
  const params = new URLSearchParams(window.location.search);
  const initialScenario = params.get("scenario") ?? "seeded";

  let memory = createMemoryDashboardAdapter({
    initialRevision: initialScenario === "empty" ? null : readRevision("3"),
    initialSnapshot:
      initialScenario === "empty"
        ? { spec_version: SPEC_VERSION, pages: [], items: [] }
        : createSeededSnapshot(),
    catalog: FIXTURE_CATALOG,
    now: () => FIXED_FETCHED_AT,
  });

  let pendingLoadError = initialScenario === "load-error";
  let pendingSlowLoad = initialScenario === "slow-load";
  let resolveSlowLoad: (() => void) | null = null;

  const [slowWaiting, setSlowWaiting] = createSignal(pendingSlowLoad);
  const [saveFaultMode, setSaveFaultMode] = createSignal<SaveFaultMode>("normal");
  const [adapterEpoch, setAdapterEpoch] = createSignal(0);
  const [serverRev, setServerRev] = createSignal<DashboardRevision | null>(memory.getCurrentDocument().revision);
  const [draftJson, setDraftJson] = createSignal("");
  const [persistedJson, setPersistedJson] = createSignal(
    JSON.stringify(memory.getCurrentDocument().snapshot, null, 2),
  );

  function createHarnessAdapter(): DashboardBuilderAdapter {
    return {
      async load(projectId, signal) {
        if (pendingSlowLoad) {
          pendingSlowLoad = false;
          setSlowWaiting(true);
          await new Promise<void>((resolve) => {
            resolveSlowLoad = () => {
              setSlowWaiting(false);
              resolve();
            };
          });
        }
        if (pendingLoadError) {
          pendingLoadError = false;
          return {
            kind: "error",
            code: "service_unavailable",
            message: "Fixture simulated initial load failure.",
            retryable: true,
          };
        }
        const res = await memory.load(projectId, signal);
        if (res.kind === "ok") {
          setServerRev(res.document.revision);
          setPersistedJson(JSON.stringify(res.document.snapshot, null, 2));
        }
        return res;
      },
      async save(request, signal) {
        const fault = saveFaultMode();
        if (fault === "server_error") {
          setSaveFaultMode("normal");
          return {
            kind: "error",
            code: "save_failed",
            message: "Transient 503 error while writing dashboard revision.",
            retryable: true,
          };
        }
        if (fault === "validation_error") {
          setSaveFaultMode("normal");
          return {
            kind: "validation_error",
            message: "Server validation rejected the dashboard spec.",
            issues: [
              {
                path: "items[0].query.source",
                message: 'Field "legacy_sku" (fld_01RETIRED01) is retired in registry snapshot v12.',
              },
            ],
          };
        }
        const res = await memory.save(request, signal);
        if (res.kind === "saved") {
          setServerRev(res.document.revision);
          setPersistedJson(JSON.stringify(res.document.snapshot, null, 2));
        } else if (res.kind === "stale_revision") {
          setServerRev(res.currentRevision);
        }
        return res;
      },
    };
  }

  const [adapter, setAdapter] = createSignal<DashboardBuilderAdapter>(createHarnessAdapter());

  function resetTo(kind: "seeded" | "empty") {
    pendingLoadError = false;
    pendingSlowLoad = false;
    setSlowWaiting(false);
    setSaveFaultMode("normal");
    memory = createMemoryDashboardAdapter({
      initialRevision: kind === "empty" ? null : readRevision("3"),
      initialSnapshot:
        kind === "empty"
          ? { spec_version: SPEC_VERSION, pages: [], items: [] }
          : createSeededSnapshot(),
      catalog: FIXTURE_CATALOG,
      now: () => FIXED_FETCHED_AT,
    });
    setServerRev(memory.getCurrentDocument().revision);
    setPersistedJson(JSON.stringify(memory.getCurrentDocument().snapshot, null, 2));
    setAdapterEpoch((n) => n + 1);
    setAdapter(createHarnessAdapter());
  }

  function simulateServerBump() {
    const doc = memory.advanceServerRevision((curr) => {
      const targetPage = curr.pages[0];
      if (!targetPage) return curr;
      const next = BigInt(memory.getCurrentDocument().revision ?? "0") + 1n;
      return addSection(curr, targetPage.id, `Remote update v${next}`).snapshot;
    });
    setServerRev(doc.revision);
    setPersistedJson(JSON.stringify(doc.snapshot, null, 2));
  }

  return (
    <>
      <aside class="harnessBar" aria-label="Fixture adapter harness">
        <div class="harnessGroup">
          <span class="harnessTitle">Fixture harness</span>
          <span data-server-rev={String(serverRev() ?? "none")}>
            Server rev: <strong>{serverRev() ?? "unpublished"}</strong>
          </span>
          <Show when={slowWaiting()}>
            <button
              type="button"
              class="harnessButton"
              onClick={() => resolveSlowLoad?.()}
            >
              Finish initial load
            </button>
          </Show>
        </div>

        <div class="harnessGroup">
          <label for="harness-save-mode">Next save:</label>
          <select
            id="harness-save-mode"
            class="harnessSelect"
            value={saveFaultMode()}
            onChange={(e) => setSaveFaultMode(e.currentTarget.value as SaveFaultMode)}
          >
            <option value="normal">Normal</option>
            <option value="server_error">Fail once (503)</option>
            <option value="validation_error">Reject once (retired field)</option>
          </select>

          <button type="button" class="harnessButton" onClick={simulateServerBump}>
            Simulate concurrent edit
          </button>
          <button type="button" class="harnessButton" onClick={() => resetTo("seeded")}>
            Reset seeded
          </button>
          <button type="button" class="harnessButton" onClick={() => resetTo("empty")}>
            Reset empty
          </button>
        </div>
      </aside>

      <DashboardBuilder
        projectId={`proj_storefront_${adapterEpoch()}`}
        projectLabel="Storefront Dashboards"
        project={{ org: "acme", slug: "storefront" }}
        adapter={adapter()}
        resolveItemData={resolveFixtureItemData}
        now={() => FIXED_NOW_MS}
        onSnapshotChange={({ snapshot }) => {
          setDraftJson(JSON.stringify(snapshot, null, 2));
        }}
      />

      <details class="auditPanel">
        <summary class="auditSummary">Persisted &amp; draft spec inspector (12-column JSON)</summary>
        <div class="auditGrid">
          <div>
            <strong>Draft snapshot</strong>
            <pre class="auditPre" data-draft-snapshot="true">
              {draftJson()}
            </pre>
          </div>
          <div>
            <strong>Persisted server snapshot</strong>
            <pre class="auditPre" data-persisted-snapshot="true">
              {persistedJson()}
            </pre>
          </div>
        </div>
      </details>
    </>
  );
}

render(() => <BuilderFixtureApp />, document.getElementById("fixture")!);
