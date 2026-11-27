import type { LogLine } from "../../../src/api/logs.ts";
import {
  prepareAnnotations,
  type DashboardAnnotation,
  type DrillDownProject,
  type InspectItem,
  type InspectSampleRow,
  type TimeSeriesDataCompat,
} from "../../../src/dashboard/inspect/index.ts";

export const FIXTURE_PROJECT: DrillDownProject = {
  org: { slug: "acme" },
  slug: "storefront",
};

export const FIXTURE_NOW = new Date("2026-11-26T14:25:00Z");
export const FIXTURE_NOW_MS = FIXTURE_NOW.getTime();
export const FIXTURE_FETCHED_AT = "2026-11-26T14:20:00Z";

export const TIMESERIES_DATA: TimeSeriesDataCompat = {
  series: [
    {
      id: "revenue",
      name: "Revenue (USD)",
      points: [
        { timestamp: "2026-11-26T09:00:00Z", value: 4120 },
        { timestamp: "2026-11-26T10:00:00Z", value: 4680 },
        { timestamp: "2026-11-26T11:00:00Z", value: 3890 },
        { timestamp: "2026-11-26T12:00:00Z", value: 5140 },
        { timestamp: "2026-11-26T13:00:00Z", value: 5790 },
        { timestamp: "2026-11-26T14:00:00Z", value: 6240 },
      ],
    },
  ],
};

export const STANDARD_ANNOTATIONS: readonly DashboardAnnotation[] = [
  {
    id: "dep_release_214",
    kind: "deploys",
    timestamp: "2026-11-26T10:15:00Z",
    release: "v2.14.0",
    service: "checkout",
    commitSha: "9f8e7d6c",
    commitUrl: "https://github.com/acme/storefront/commit/9f8e7d6c",
    origin: "deployment_status",
  },
  {
    // Duplicate deploy for the same service + commit within 10 minutes — must collapse.
    id: "dep_release_214_dup",
    kind: "deploys",
    timestamp: "2026-11-26T10:19:00Z",
    release: "v2.14.0",
    service: "checkout",
    commitSha: "9f8e7d6c",
    commitUrl: "https://github.com/acme/storefront/commit/9f8e7d6c",
    origin: "first_release_record",
  },
  {
    id: "inc_checkout_errors",
    kind: "alerts",
    openedAt: "2026-11-26T10:45:00Z",
    resolvedAt: "2026-11-26T11:30:00Z",
    ruleId: "alr_01JDB2K8P0",
    ruleName: "Checkout error rate > 2%",
    severity: "critical",
    eventTypes: ["evt_01JD8Q2KZZ"],
    incidentUrl: "/acme/storefront/alerts/incidents/inc_01JDB9001",
  },
  {
    id: "inc_test_hidden",
    kind: "alerts",
    openedAt: "2026-11-26T11:45:00Z",
    resolvedAt: "2026-11-26T11:50:00Z",
    ruleId: "alr_01JDB2K8P0",
    ruleName: "Hidden test incident",
    severity: "critical",
    eventTypes: ["evt_01JD8Q2KZZ"],
    isTest: true,
    incidentUrl: "/acme/storefront/alerts/incidents/inc_test",
  },
  {
    id: "prs_currency_v4",
    kind: "parser_changes",
    timestamp: "2026-11-26T12:30:00Z",
    specVersion: 4,
    templateId: "tpl_01JD8Q2M4K",
    eventTypes: ["evt_01JD8Q2KZZ"],
    summary: "Extract amount_usd as Decimal",
    diffUrl: "/acme/storefront/registry/templates/tpl_01JD8Q2M4K?diff=3..4",
  },
];

export const DENSE_ANNOTATIONS: readonly DashboardAnnotation[] = [
  ...STANDARD_ANNOTATIONS,
  ...Array.from({ length: 60 }, (_, index): DashboardAnnotation => {
    const startMs = Date.parse("2026-11-26T09:05:00Z") + index * 4 * 60_000;
    if (index % 3 === 0) {
      return {
        id: `dep_dense_${String(index).padStart(2, "0")}`,
        kind: "deploys",
        timestamp: startMs,
        release: `v2.14.${index + 1}`,
        service: "checkout",
        commitSha: `sha${String(index).padStart(4, "0")}`,
        commitUrl: `https://github.com/acme/storefront/commit/sha${String(index).padStart(4, "0")}`,
        origin: "push",
      };
    }
    if (index % 3 === 1) {
      return {
        id: `inc_dense_${String(index).padStart(2, "0")}`,
        kind: "alerts",
        openedAt: startMs,
        resolvedAt: startMs + 2 * 60_000,
        ruleId: "alr_01JDB2K8P1",
        ruleName: `Latency spike #${index}`,
        severity: "warning",
        projectWide: true,
        incidentUrl: `/acme/storefront/alerts/incidents/inc_dense_${index}`,
      };
    }
    return {
      id: `prs_dense_${String(index).padStart(2, "0")}`,
      kind: "parser_changes",
      timestamp: startMs,
      specVersion: 10 + index,
      templateId: "tpl_01JD8Q2M4K",
      eventTypes: ["evt_01JD8Q2KZZ"],
      summary: `Parser refinement #${index}`,
      diffUrl: `/acme/storefront/registry/templates/tpl_01JD8Q2M4K?diff=${9 + index}..${10 + index}`,
    };
  }),
];

function tenRows(builder: (index: number) => InspectSampleRow, count = 10): readonly InspectSampleRow[] {
  return Array.from({ length: count }, (_, index) => builder(index));
}

export const LOG_STREAM_LINES: readonly LogLine[] = Array.from({ length: 10 }, (_, index) => ({
  tsNs: BigInt(Date.parse("2026-11-26T14:19:00Z") - index * 15_000) * 1_000_000n,
  recSeq: BigInt(9001 - index),
  env: "production",
  service: index % 2 === 0 ? "checkout" : "billing",
  release: "v2.14.0",
  severity: index % 3 === 0 ? 17 : 9,
  templateId: "10042",
  eventId: `700${index}`,
  body: `order_paid order_id=ord_${1040 + index} amount_usd=${(49.5 + index * 12).toFixed(2)}`,
}));

export const INSPECT_ITEMS: readonly InspectItem[] = [
  {
    id: "itm_01JDA0V7Q1",
    primitive: "metric_tile",
    title: "Daily revenue",
    description: "Total amount_usd on order.paid compared against the prior period.",
    query: {
      kind: "ir",
      ir: {
        kind: "scalar",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [{ name: "revenue", agg: "sum", field: "fld_01JD8Q2M9B" }],
        filters: [{ field: "env", op: "eq", value: "production" }],
        time: { range: "24h", compare: "previous_period" },
      },
    },
    compiledSql:
      "SELECT sum(num_0) AS revenue\nFROM events\nWHERE project_id = {project_id:UUID}\n  AND event_type_id = 'evt_01JD8Q2KZZ'\n  AND env = 'production'\n  AND ts >= {from:DateTime64(9)} AND ts < {until:DateTime64(9)}",
    sampleRows: tenRows((i) => ({
      ts: `2026-11-26T14:${String(10 + i).padStart(2, "0")}:00Z`,
      order_id: `ord_${2000 + i}`,
      amount_usd: 120 + i * 35,
      env: "production",
    })),
    ownership: { origin: "agent", pinned: true, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ11",
      reason: "order.paid carries a currency field and fires 1,240 times per day.",
      archetype: "revenue_over_time",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "fresh",
      durationMs: 28,
      rowCount: 1240,
    },
    link: { to: "logs", filters_from: ["time", "scope"] },
    drillDownContext: {
      project: FIXTURE_PROJECT,
      time: { kind: "relative", range: "24h" },
      scope: { env: "production" },
      nowMs: FIXTURE_NOW_MS,
    },
  },
  {
    id: "itm_01JDA0V7Q2",
    primitive: "timeseries",
    title: "Revenue per hour",
    description: "Hourly amount_usd sum on order.paid with deploys, alerts, and parser overlays.",
    query: {
      kind: "ir",
      ir: {
        kind: "series",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [
          { name: "revenue", agg: "sum", field: "fld_01JD8Q2M9B" },
          { name: "orders", agg: "count" },
        ],
        filters: [{ field: "env", op: "eq", value: "production" }],
        group_by: [],
        time: { range: "6h", interval: "1h", compare: "previous_period" },
      },
    },
    compiledSql:
      "SELECT toStartOfInterval(ts, INTERVAL 1 HOUR) AS bucket,\n       sum(num_0) AS revenue,\n       count() AS orders\nFROM events\nWHERE project_id = {project_id:UUID}\n  AND event_type_id = 'evt_01JD8Q2KZZ'\n  AND env = 'production'\nGROUP BY bucket\nORDER BY bucket ASC",
    // Provide 12 rows to verify the drawer caps rendered sample rows to 10.
    sampleRows: tenRows(
      (i) => ({
        bucket: `2026-11-26T${String(3 + i).padStart(2, "0")}:00:00Z`,
        revenue: 3200 + i * 290,
        orders: 42 + i * 4,
        env: "production",
      }),
      12,
    ),
    ownership: { origin: "agent", pinned: false, user_modified: ["title"] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ11",
      reason: "Tracks hourly checkout revenue alongside deploys and alert incidents.",
      archetype: "revenue_over_time",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "cached",
      durationMs: 41,
      rowCount: 1240,
    },
    link: { to: "logs", filters_from: ["time", "scope", "group"] },
    drillDownContext: {
      project: FIXTURE_PROJECT,
      time: { kind: "relative", range: "6h" },
      scope: { env: "production" },
      group: { field: "service", value: "checkout" },
      nowMs: FIXTURE_NOW_MS,
    },
    annotations: prepareAnnotations(STANDARD_ANNOTATIONS, {
      enabledSources: ["deploys", "alerts", "parser_changes"],
      itemEventTypes: ["evt_01JD8Q2KZZ"],
    }),
  },
  {
    id: "itm_01JDA0V7Q3",
    primitive: "bar",
    title: "Requests by service",
    description: "Top services by request count over the last 24 hours.",
    query: {
      kind: "ir",
      ir: {
        kind: "breakdown",
        source: { scope: "project" },
        measures: [{ name: "requests", agg: "count" }],
        group_by: ["service"],
        limit: 5,
        other_bucket: true,
        time: { range: "24h" },
      },
    },
    compiledSql:
      "SELECT service, sum(count) AS requests\nFROM template_counts_1m\nWHERE project_id = {project_id:UUID}\n  AND bucket >= {from:DateTime}\nGROUP BY service\nORDER BY requests DESC\nLIMIT 5",
    sampleRows: tenRows((i) => ({
      service: ["checkout", "search", "account", "billing", "catalog", "cart", "auth", "shipping", "notify", "webhooks"][i],
      requests: 1240 - i * 95,
      env: "production",
    })),
    ownership: { origin: "agent", pinned: false, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ11",
      reason: "Ranks project traffic across active services.",
      archetype: "throughput",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "fresh",
      durationMs: 19,
      rowCount: 18,
    },
    link: { to: "page", page: "pg_01JDA0V002", filters_from: ["time", "scope", "group"] },
    drillDownContext: {
      project: FIXTURE_PROJECT,
      time: { kind: "relative", range: "24h" },
      scope: { env: "production" },
      group: { field: "service", value: "checkout" },
      nowMs: FIXTURE_NOW_MS,
    },
  },
  {
    id: "itm_01JDA0V7Q4",
    primitive: "funnel",
    title: "Checkout conversion",
    description: "Ordered conversion from cart viewed through payment confirmed.",
    query: {
      kind: "ir",
      ir: {
        kind: "funnel",
        source: { events: ["evt_cart_view", "evt_checkout_start", "evt_01JD8Q2KZZ"] },
        entity: "actor",
        steps: [
          { event: "evt_cart_view", label: "Cart viewed" },
          { event: "evt_checkout_start", label: "Checkout started" },
          { event: "evt_01JD8Q2KZZ", label: "Order paid" },
        ],
        window: "1h",
        time: { range: "7d" },
      },
    },
    compiledSql:
      "SELECT level, count() AS actors\nFROM (\n  SELECT actor, windowFunnel(3600)(ts, event_type_id = 'evt_cart_view', event_type_id = 'evt_checkout_start', event_type_id = 'evt_01JD8Q2KZZ') AS level\n  FROM events\n  WHERE project_id = {project_id:UUID}\n  GROUP BY actor\n)\nGROUP BY level",
    sampleRows: tenRows((i) => ({
      actor: `usr_${3100 + i}`,
      max_step: (i % 3) + 1,
      elapsed_sec: 85 + i * 23,
    })),
    ownership: { origin: "agent", pinned: false, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ12",
      reason: "Three ordered checkout events share actor identity.",
      archetype: "checkout_funnel",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "cached",
      durationMs: 112,
      rowCount: 4820,
    },
  },
  {
    id: "itm_01JDA0V7Q5",
    primitive: "retention",
    title: "Weekly actor retention",
    description: "Share of newly signed-up actors returning in subsequent weeks.",
    query: {
      kind: "ir",
      ir: {
        kind: "retention",
        source: { events: ["evt_signup", "evt_01JD8Q2KZZ"] },
        entity: "actor",
        cohort: { event: "evt_signup" },
        return: { event: "evt_01JD8Q2KZZ" },
        period: "week",
        periods: 4,
        time: { range: "30d" },
      },
    },
    compiledSql:
      "SELECT cohort_week, period_offset, uniqExact(actor) AS returning_actors\nFROM events\nWHERE project_id = {project_id:UUID}\nGROUP BY cohort_week, period_offset\nORDER BY cohort_week, period_offset",
    sampleRows: tenRows((i) => ({
      cohort: `2026-W${44 + Math.floor(i / 3)}`,
      period_offset: i % 4,
      returning_actors: 420 - i * 28,
      retention_rate: Number((1 - (i % 4) * 0.18).toFixed(2)),
    })),
    ownership: { origin: "agent", pinned: false, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ12",
      reason: "Signup and return events both carry actor.",
      archetype: "actor_retention",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "stale",
      staleReason: "Serving cached cohort grid while refresh runs.",
      durationMs: 245,
      rowCount: 312,
    },
  },
  {
    id: "itm_01JDA0V7Q6",
    primitive: "distribution",
    title: "Checkout latency distribution",
    description: "Histogram and latency percentiles for checkout duration_ms.",
    query: {
      kind: "ir",
      ir: {
        kind: "distribution",
        source: { event: "evt_01JD8Q2KZZ" },
        field: "fld_duration_ms",
        buckets: 6,
        percentiles: ["p50", "p90", "p95", "p99"],
        time: { range: "24h" },
      },
    },
    compiledSql:
      "SELECT histogram(6)(num_1) AS buckets,\n       quantiles(0.5, 0.9, 0.95, 0.99)(num_1) AS pcts\nFROM events\nWHERE project_id = {project_id:UUID}\n  AND event_type_id = 'evt_01JD8Q2KZZ'",
    sampleRows: tenRows((i) => ({
      event_id: `ev_${8800 + i}`,
      duration_ms: 42 + i * 38,
      service: "checkout",
    })),
    ownership: { origin: "agent", pinned: false, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ12",
      reason: "duration_ms has over 1,000 numeric observations in 7 days.",
      archetype: "latency_percentiles",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "fresh",
      durationMs: 64,
      rowCount: 15800,
    },
  },
  {
    id: "itm_01JDA0V7Q7",
    primitive: "heatmap",
    title: "Traffic by hour and weekday",
    description: "Two-dimensional request volume across time of day and weekday.",
    query: {
      kind: "ir",
      ir: {
        kind: "breakdown",
        source: { event: "evt_01JD8Q2KZZ" },
        measures: [{ name: "orders", agg: "count" }],
        group_by: ["fld_hour_bucket", "fld_weekday"],
        time: { range: "7d" },
      },
    },
    compiledSql:
      "SELECT str_0 AS hour_bucket, str_1 AS weekday, count() AS orders\nFROM events\nWHERE project_id = {project_id:UUID}\n  AND event_type_id = 'evt_01JD8Q2KZZ'\nGROUP BY hour_bucket, weekday",
    sampleRows: tenRows((i) => ({
      weekday: ["Mon", "Tue", "Wed", "Thu", "Fri"][i % 5],
      hour: ["00:00", "06:00", "12:00", "18:00"][i % 4],
      orders: 28 + i * 19,
    })),
    ownership: { origin: "user", pinned: false, user_modified: ["config.scale"] },
    provenance: {
      created_by: "chat",
      thread: "thr_01JDB2J9AA",
      reason: "Saved from chat analysis of peak shopping windows.",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "cached",
      durationMs: 53,
      rowCount: 28,
    },
  },
  {
    id: "itm_01JDA0V7Q8",
    primitive: "table",
    title: "Service breakdown table",
    description: "Aggregated requests and error counts per service; click any row to inspect its logs.",
    query: {
      kind: "ir",
      ir: {
        kind: "breakdown",
        source: { scope: "project" },
        measures: [
          { name: "requests", agg: "count" },
          { name: "errors", agg: "count", where: [{ field: "severity", op: "gte", value: 17 }] },
        ],
        group_by: ["service"],
        time: { range: "24h" },
      },
    },
    compiledSql:
      "SELECT service,\n       sum(count) AS requests,\n       sumIf(count, severity >= 17) AS errors\nFROM template_counts_1m\nWHERE project_id = {project_id:UUID}\nGROUP BY service\nORDER BY requests DESC",
    sampleRows: tenRows((i) => ({
      service: ["checkout", "search", "account", "billing", "catalog", "cart", "auth", "shipping", "notify", "webhooks"][i],
      requests: 1420 - i * 110,
      errors: 18 - (i % 6) * 2,
    })),
    ownership: { origin: "agent", pinned: false, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ11",
      reason: "Summarizes service health with direct drill-down into filtered logs.",
      archetype: "error_rate",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "fresh",
      durationMs: 22,
      rowCount: 10,
    },
    link: { to: "logs", filters_from: ["time", "scope", "group"] },
    drillDownContext: {
      project: FIXTURE_PROJECT,
      time: { kind: "relative", range: "24h" },
      scope: { env: "production" },
      group: { field: "service", value: "checkout" },
      nowMs: FIXTURE_NOW_MS,
    },
  },
  {
    id: "itm_01JDA0V7Q9",
    primitive: "log_stream",
    title: "Recent checkout logs",
    description: "Matching production log lines from checkout and billing services.",
    query: {
      kind: "ir",
      ir: {
        kind: "logs",
        source: { scope: "project" },
        filters: [{ field: "env", op: "eq", value: "production" }],
        text: "order_paid",
        limit: 50,
        time: { range: "1h" },
      },
    },
    compiledSql:
      "SELECT ts_ns, rec_seq, severity, service, env, release, body\nFROM logs\nWHERE project_id = {project_id:UUID}\n  AND env = 'production'\n  AND hasToken(body, 'order_paid')\nORDER BY ts_ns DESC, rec_seq DESC\nLIMIT 50",
    sampleRows: LOG_STREAM_LINES.map((line) => ({
      ts_ns: line.tsNs.toString(),
      service: line.service,
      severity: line.severity,
      body: line.body,
    })),
    ownership: { origin: "user", pinned: false, user_modified: [] },
    provenance: {
      created_by: "user",
      reason: "Pinned stream for watching order_paid settlement logs.",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "live",
      durationMs: 16,
      rowCount: 50,
    },
  },
  {
    id: "itm_01JDA0V7QA",
    primitive: "entity_list",
    title: "Top accounts by revenue",
    description: "Accounts ranked by completed order volume; click an account to open its entity timeline.",
    query: {
      kind: "ir",
      ir: {
        kind: "entities",
        source: { event: "evt_01JD8Q2KZZ" },
        entity: "account",
        measures: [
          { name: "revenue", agg: "sum", field: "fld_01JD8Q2M9B" },
          { name: "orders", agg: "count" },
        ],
        sort: { by: "revenue", direction: "desc" },
        limit: 10,
        time: { range: "7d" },
      },
    },
    compiledSql:
      "SELECT account, sum(num_0) AS revenue, count() AS orders\nFROM events\nWHERE project_id = {project_id:UUID}\n  AND event_type_id = 'evt_01JD8Q2KZZ'\nGROUP BY account\nORDER BY revenue DESC\nLIMIT 10",
    sampleRows: tenRows((i) => ({
      rank: i + 1,
      account: `acct_${["acme", "globex", "initech", "umbrella", "soylent", "hooli", "piedpiper", "stark", "wayne", "wonka"][i]}`,
      revenue: 5800 - i * 420,
      orders: 48 - i * 3,
    })),
    ownership: { origin: "agent", pinned: false, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ11",
      reason: "order.paid carries account identity on 94% of rows.",
      archetype: "active_accounts",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "fresh",
      durationMs: 37,
      rowCount: 128,
    },
    link: { to: "entity_timeline", entity: "account", filters_from: ["time", "scope"] },
    drillDownContext: {
      project: FIXTURE_PROJECT,
      time: { kind: "relative", range: "7d" },
      scope: { env: "production" },
      entity: { kind: "account", id: "acct_acme" },
      nowMs: FIXTURE_NOW_MS,
    },
  },
  {
    id: "itm_01JDA0V7QB",
    primitive: "entity_timeline",
    title: "Account activity timeline",
    description: "Chronological event stream for account acct_acme.",
    query: {
      kind: "ir",
      ir: {
        kind: "entity_timeline",
        source: { events: ["evt_cart_view", "evt_01JD8Q2KZZ"] },
        entity: "account",
        entity_value: "acct_acme",
        limit: 100,
        order: "asc",
        time: { range: "7d" },
      },
    },
    compiledSql:
      "SELECT ts, event_type_id, actor, num_0 AS amount_usd\nFROM events\nWHERE project_id = {project_id:UUID}\n  AND account = 'acct_acme'\nORDER BY ts ASC\nLIMIT 100",
    sampleRows: tenRows((i) => ({
      ts: `2026-11-26T13:${String(10 + i * 5).padStart(2, "0")}:00Z`,
      event: i % 2 === 0 ? "cart.viewed" : "order.paid",
      actor: `usr_${500 + (i % 3)}`,
      amount_usd: i % 2 === 0 ? null : 240 + i * 30,
    })),
    ownership: { origin: "user", pinned: false, user_modified: [] },
    provenance: {
      created_by: "user",
      reason: "Opened from Top accounts drill-down to investigate enterprise onboarding.",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "fresh",
      durationMs: 31,
      rowCount: 42,
    },
  },
  {
    id: "itm_01JDA0V7QC",
    primitive: "alert_list",
    title: "Active checkout incidents",
    description: "Open and recent incidents for checkout alert rules.",
    query: {
      kind: "alert_rules",
      rules: ["alr_01JDB2K8P0", "alr_01JDB2K8P1"],
      states: ["firing", "acknowledged", "resolved"],
    },
    compiledSql:
      "SELECT id, rule_id, rule_name, state, severity, opened_at, resolved_at\nFROM alert_incidents\nWHERE project_id = $1\n  AND rule_id = ANY($2)\n  AND state = ANY($3)\n  AND is_test = FALSE\nORDER BY opened_at DESC\nLIMIT 50",
    sampleRows: tenRows((i) => ({
      incident_id: `inc_01JDB90${String(i).padStart(2, "0")}`,
      rule: i % 2 === 0 ? "Checkout error rate > 2%" : "Ingestion lag elevated",
      state: i === 0 ? "firing" : i === 1 ? "acknowledged" : "resolved",
      opened_at: `2026-11-26T${String(5 + i).padStart(2, "0")}:15:00Z`,
    })),
    ownership: { origin: "system", pinned: true, user_modified: [] },
    provenance: {
      created_by: "system",
      reason: "Starter alert rules automatically surface checkout and ingestion incidents.",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "live",
      durationMs: 9,
      rowCount: 10,
    },
  },
  {
    id: "itm_01JDA0V7QD",
    primitive: "note",
    title: "Release summary note",
    description: "Plain text summary with bound scalar query values only.",
    query: {
      kind: "bindings",
      bindings: {
        revenue: {
          query: {
            kind: "scalar",
            source: { event: "evt_01JD8Q2KZZ" },
            measures: [{ name: "revenue", agg: "sum", field: "fld_01JD8Q2M9B" }],
            time: { range: "24h" },
          },
          measure: "revenue",
          format: "currency_usd",
        },
        orders: {
          query: {
            kind: "scalar",
            source: { event: "evt_01JD8Q2KZZ" },
            measures: [{ name: "orders", agg: "count" }],
            time: { range: "24h" },
          },
          measure: "orders",
          format: "number",
        },
      },
    },
    compiledSql:
      "SELECT sum(num_0) AS revenue, count() AS orders\nFROM events\nWHERE project_id = {project_id:UUID}\n  AND event_type_id = 'evt_01JD8Q2KZZ'\n  AND ts >= {from:DateTime64(9)} AND ts < {until:DateTime64(9)}",
    sampleRows: tenRows((i) => ({
      ts: `2026-11-26T14:${String(i).padStart(2, "0")}:00Z`,
      order_id: `ord_${4100 + i}`,
      amount_usd: 89 + i * 15,
    })),
    ownership: { origin: "agent", pinned: false, user_modified: [] },
    provenance: {
      created_by: "dashboard-agent",
      run: "run_01JDA0TZ11",
      reason: "Provides executive context with live query bindings and no hard-coded numbers.",
    },
    freshness: {
      fetchedAt: FIXTURE_FETCHED_AT,
      cacheState: "cached",
      durationMs: 14,
      rowCount: 1240,
    },
  },
];
