import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

const base = "/acme/storefront/dashboards";
const api = "/v1/projects/42/dashboard";
const ownership = { origin: "user", pinned: false, user_modified: [] };
const absolute = { from: "2026-11-26T00:00:00Z", until: "2026-11-27T00:00:00Z", compare: "previous_period" };
const event = { event: "evt_Checkout" };
const measuredAt = Date.parse("2026-11-26T15:30:00Z");
const total = { name: "orders", agg: "count" };

test.use({ baseURL: REAL_API_URL, locale: "en-US", timezoneId: "UTC" });

test.beforeEach(async ({ page }) => {
  await page.route("**/v1/session", (route) => route.fulfill({ json: {
    user: { id: "demo", name: "Demo", email: "demo@example.test" },
    orgs: [{ id: "org-acme", slug: "acme", name: "Acme",
      projects: [{ id: "42", slug: "storefront", name: "Storefront" }] }],
    csrf_token: "fixture-dashboard-csrf",
  } }));
});

function metric(id: string, title: string, query: object) {
  return { id, title, primitive: "metric_tile", ownership, layout: { w: 3, h: 1 },
    config: { format: "integer", compare: "none" }, query };
}

async function openDashboard(page: Page, pages: object[], items: object[], route = base) {
  await page.route(`**${api}`, (request) => request.fulfill({ json: {
    revision: "9007199254740993", snapshot: { spec_version: 1, pages, items },
  } }));
  await page.goto(route);
}

function grouped(rows: object[], measures: string[], group_by: string[]) {
  return { rows, row_count: rows.length, measures, group_by, queried_at_ms: measuredAt };
}

test("loads the selected saved page, preserves its time window, and renders exact table cells", async ({ page }) => {
  const seen: unknown[] = [];
  const item = metric("itm_Orders", "Orders", { kind: "series", source: event, measures: [total], time: { ...absolute, interval: "1h" } });
  const table = { id: "itm_Ledger", title: "Ledger", primitive: "table", ownership, layout: { w: 8, h: 2 },
    config: { columns: [{ key: "env", label: "Environment" }, { key: "orders", label: "Orders", format: "integer" }] },
    query: { kind: "breakdown", source: event, group_by: ["env"], measures: [total], time: absolute } };
  const pages = [
    { id: "pg_Overview", title: "Overview", sections: [{ id: "sec_Totals", title: "Totals", items: [item.id] }] },
    { id: "pg_Ledger", title: "Ledger detail", sections: [{ id: "sec_Ledger", title: "Rows", items: [table.id] }] },
  ];
  await page.route(`**${api}/query`, async (route) => {
    const request = route.request();
    expect(request.headers()["x-csrf-token"]).toBe("fixture-dashboard-csrf");
    const query = request.postDataJSON();
    seen.push(query);
    if (query.kind === "scalar") {
      await route.fulfill({ json: { current: { orders: "57" }, previous: { orders: "10" }, queried_at_ms: measuredAt } });
    } else if (query.kind === "series") {
      await route.fulfill({ json: grouped([
        { bucket: "2026-11-26 14:00:00.000000000", period: 0, m0: "12" },
        { bucket: "2026-11-26 15:00:00.000000000", period: 0, m0: "15" },
      ], ["orders"], []) });
    } else {
      await route.fulfill({ json: grouped([{ d0: "production", is_other: false, period: 0, m0: "9007199254740995" }],
        ["orders"], ["env"]) });
    }
  });

  await openDashboard(page, pages, [item, table]);
  const card = page.getByRole("article", { name: "Orders", exact: true });
  await expect(card.getByText("57", { exact: true })).toBeVisible();
  await expect(card.getByRole("img", { name: "Orders trend" })).toBeVisible();
  const a11y = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21aa", "wcag22aa"]).analyze();
  expect(a11y.violations).toEqual([]);
  expect(seen).toEqual([
    { kind: "scalar", source: event, measures: [total], time: absolute },
    item.query,
  ]);
  await page.getByRole("link", { name: "Ledger detail" }).click();
  await expect(page).toHaveURL(`${base}/pg_Ledger`);
  await expect(page.getByRole("heading", { name: "Ledger detail" })).toBeVisible();
  await expect(page.getByRole("cell", { name: "9007199254740995" })).toBeVisible();
  await page.reload();
  await expect(page.getByRole("cell", { name: "production" })).toBeVisible();
  await expect(page.getByRole("link", { name: "Ledger detail" })).toHaveAttribute("aria-current", "page");
});

test("reissues a visible query when its page filter changes", async ({ page }) => {
  const requests: unknown[] = [];
  const item = metric("itm_Orders", "Orders", { kind: "scalar", source: event, measures: [total] });
  await page.route(`**${api}/query`, (route) => {
    const query = route.request().postDataJSON();
    requests.push(query.time);
    return route.fulfill({ json: {
      current: { orders: query.time.range === "7d" ? "71" : "23" }, previous: null, queried_at_ms: measuredAt,
    } });
  });
  await openDashboard(page, [{
    id: "pg_Orders", title: "Orders page", filter_bar: { controls: [{ primitive: "time_range", default: "7d" }] },
    sections: [{ id: "sec_Orders", title: "Order totals", items: [item.id] }],
  }], [item]);
  const card = page.getByRole("article", { name: "Orders", exact: true });
  await expect(card.getByText("71", { exact: true })).toBeVisible();
  await page.getByLabel("Time range", { exact: true }).selectOption("24h");
  await expect(card.getByText("23", { exact: true })).toBeVisible();
  expect(requests).toEqual([{ range: "7d" }, { range: "24h" }]);
});

test("uses the saved measure and format for a note binding", async ({ page }) => {
  const note = { id: "itm_Basket", title: "Basket notes", primitive: "note", ownership, layout: { w: 8, h: 1 },
    config: {
      text: "Average basket {{basket}}.",
      bindings: {
        basket: {
          query: { kind: "scalar", source: event, measures: [total, { name: "average", agg: "avg", field: "fld_Basket" }] },
          measure: "average",
          format: "currency_eur",
        },
      },
    },
  };
  await page.route(`**${api}/query`, (route) => route.fulfill({ json: {
    current: { orders: "15", average: "24.65" }, previous: null, queried_at_ms: measuredAt,
  } }));
  await openDashboard(page, [{
    id: "pg_Baskets", title: "Baskets", sections: [{ id: "sec_Notes", title: "Notes", items: [note.id] }],
  }], [note]);
  await expect(page.getByRole("article", { name: "Dashboard note" })).toHaveText("Average basket €24.65.");
});

test("inspects the current query, SQL, provenance and a ten-row sample", async ({ page }) => {
  const query = { kind: "breakdown", source: event, group_by: ["env"], measures: [total] };
  const item = { id: "itm_Inspect", title: "Orders by environment", primitive: "table", ownership,
    layout: { w: 12, h: 5 }, config: { columns: [{ key: "env" }, { key: "orders", format: "integer" }] }, query,
    provenance: { created_by: "chat", reason: "Compare order volume across environments." } };
  const requests: unknown[] = [];
  const statement = "SELECT env, count() FROM bind.events WHERE env IN {scope:Array(String)} GROUP BY env";
  await page.route(`**${api}/query`, async (route) => {
    requests.push(route.request().postDataJSON());
    const rows = Array.from({ length: 12 }, (_, index) => ({ d0: `env-${index}`, m0: `${index + 1}` }));
    await route.fulfill({ json: { ...grouped(rows, ["orders"], ["env"]),
      inspection: { sql: statement, row_count: 12, cache_hit: true } } });
  });
  await openDashboard(page, [{ id: "pg_Inspection", title: "Orders",
    filter_bar: { controls: [{ primitive: "time_range", default: "7d" }] },
    sections: [{ id: "sec_OrderVolume", title: "Order volume", items: [item.id] }] }], [item]);
  await expect(page.getByRole("cell", { name: "env-0", exact: true })).toBeVisible();
  const trigger = page.getByRole("button", { name: "Inspect Orders by environment" });
  await trigger.focus();
  await trigger.press("Enter");
  const drawer = page.getByRole("dialog", { name: "Inspect: Orders by environment" });
  await expect(drawer.getByRole("region", { name: "Compiled SQL", exact: true })).toContainText(statement);
  await expect(drawer.getByRole("region", { name: "Query", exact: true })).toContainText('"range": "7d"');
  await expect(drawer.getByText("Compare order volume across environments.")).toBeVisible();
  await expect(drawer.getByText("Cached", { exact: true })).toBeVisible();
  await expect(drawer.getByText("10 sampled of 12 rows")).toBeVisible();
  const samples = drawer.getByRole("region", { name: "Sample rows table" });
  await expect(samples.getByRole("row")).toHaveCount(11);
  await expect(samples.getByRole("cell", { name: "env-10", exact: true })).toHaveCount(0);
  await expect(drawer.getByRole("heading", { level: 2 })).toBeFocused();
  await page.keyboard.press("Tab");
  await expect(drawer.getByRole("button", { name: "Close inspect drawer" })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(drawer).toHaveCount(0);
  await expect(trigger).toBeFocused();
  expect(requests).toHaveLength(1);
});

test("drills from a grouped table row into logs scoped to that row", async ({ page }) => {
  const item = { id: "itm_LogDrill", title: "Orders by service", primitive: "table", ownership,
    layout: { w: 12, h: 4 }, config: { columns: [{ key: "service" }, { key: "orders" }],
      row_link: { to: "logs", filters_from: ["time", "scope", "group"] } },
    query: { kind: "breakdown", source: event, group_by: ["service"], measures: [total],
      time: { range: "7d" }, filters: [{ field: "service", op: "in", value: ["checkout", "orders"] },
        { field: "env", op: "eq", value: "production" }] } };
  const window = { from_ns: "1795651200000000001", until_ns: "1795737600000000000" };
  await page.route(`**${api}/query`, (route) => route.fulfill({ json: {
    ...grouped([{ d0: "checkout", m0: "11" }, { d0: null, m0: "3", is_other: true }], ["orders"], ["service"]), window,
  } }));
  const posts: unknown[] = [];
  await page.route("**/v1/projects/42/logs/query", (route) => {
    posts.push(route.request().postDataJSON());
    return route.fulfill({ json: { rows: [], next_cursor: null } });
  });
  await openDashboard(page, [{ id: "pg_ServiceDrill", title: "Orders", sections: [
    { id: "sec_ServiceDrill", title: "Services", items: [item.id] },
  ] }], [item]);
  const table = page.getByRole("table", { name: "Orders by service" });
  const other = table.getByRole("row").filter({ hasText: "Other" });
  await expect(other).toBeVisible();
  await expect(other.getByRole("link")).toHaveCount(0);
  const action = table.getByRole("row").filter({ hasText: "checkout" }).getByRole("link", { name: "Open logs" });
  await action.focus();
  await action.press("Enter");
  await expect(page).toHaveURL(/\/acme\/storefront\/logs\?/);
  await expect.poll(() => posts).toEqual([{
    kind: "logs", ...window, limit: 200, filters: [
      { field: "service", op: "eq", value: "checkout" }, { field: "env", op: "eq", value: "production" },
    ],
  }]);
});

test("opens the projected actor's timeline from an event table", async ({ page }) => {
  const id = "actor_雪";
  const window = { from_ns: "1795651200000000001", until_ns: "1795737600000000000" };
  const item = { id: "itm_ActorDrill", title: "Order actors", primitive: "table", ownership,
    layout: { w: 12, h: 4 }, config: { columns: [{ key: "actor" }, { key: "env" }],
      row_link: { to: "entity_timeline", entity: "actor", filters_from: ["time", "group", "entity"] } },
    query: { kind: "rows", source: event, fields: ["actor", "env"], time: window } };
  const posts: unknown[] = [];
  await page.route(`**${api}/query`, (route) => {
    const request = route.request().postDataJSON();
    if (request.kind === "rows") return route.fulfill({ json: {
      rows: [{ actor: id, env: "production" }, { actor: "", env: "staging" }],
      row_count: 2, columns: ["actor", "env"], sort: { field: "actor", direction: "asc" },
      window, queried_at_ms: measuredAt,
    } });
    posts.push(request);
    return route.fulfill({ json: { events: [], next_cursor: null, window, queried_at_ms: measuredAt } });
  });
  await openDashboard(page, [{ id: "pg_ActorDrill", title: "Orders", sections: [
    { id: "sec_ActorDrill", title: "Actors", items: [item.id] },
  ] }], [item]);
  const table = page.getByRole("table", { name: "Order actors" });
  const action = table.getByRole("link", { name: "Open actor timeline" });
  await expect(action).toHaveCount(1);
  await action.click();
  await expect(page.getByRole("heading", { name: "Entity timeline" })).toBeVisible();
  await expect.poll(() => posts).toEqual([{ kind: "entity_timeline", entity: "actor", entity_value: id,
    source: { events: [event.event] }, time: window, order: "desc", filters: [{ field: "env", op: "eq", value: "production" }],
  }]);
});

test("applies typed drill-down filters on another page and clears them without a save", async ({ page }) => {
  const window = { from_ns: "1795651200000000001", until_ns: "1795737600000000000" };
  const scope = { field: "env", op: "eq", value: "production" };
  const selection = { field: "fld_Trial", op: "eq", value: true };
  const source = { id: "itm_LinkedSource", title: "Orders by trial", primitive: "table", ownership,
    layout: { w: 12, h: 3 }, config: { columns: [{ key: "fld_Trial" }, { key: "orders" }],
      row_link: { to: "page", page: "pg_Detail", filters_from: ["time", "scope", "group"] } },
    query: { kind: "breakdown", source: event, group_by: ["fld_Trial"], measures: [total],
      time: { range: "7d" }, filters: [scope] } };
  const chart = { ...source, id: "itm_LinkedChart", title: "Order trials", primitive: "bar",
    layout: { w: 12, h: 4 }, config: { orientation: "horizontal" }, link: source.config.row_link };
  const detail = { kind: "scalar", source: event, measures: [total],
    time: { range: "24h" }, filters: [{ field: "service", op: "eq", value: "checkout" }] };
  const projectTotal = { kind: "scalar", source: { scope: "project" }, measures: [{ name: "all", agg: "count" }],
    time: { range: "24h" } };
  const requests: object[] = [];
  const writes: object[] = [];
  await page.route(`**${api}/query`, (route) => {
    const query = route.request().postDataJSON();
    if (query.kind === "breakdown") return route.fulfill({ json: {
      ...grouped([{ d0: true, m0: "11" }], ["orders"], ["fld_Trial"]), window,
    } });
    requests.push(query);
    return route.fulfill({ json: { current: { orders: query.filters?.length === 3 ? "11" : "94", all: "270" },
      previous: null, queried_at_ms: measuredAt } });
  });
  await openDashboard(page, [
    { id: "pg_Overview", title: "Orders", sections: [{ id: "sec_LinkSource", title: "Analysis", items: [source.id, chart.id] }] },
    { id: "pg_Detail", title: "Order detail", filter_bar: { controls: [{ primitive: "time_range", default: "24h" }] },
      sections: [{ id: "sec_LinkTarget", title: "Orders", items: ["itm_Detail", "itm_Total"] }] },
  ], [source, chart, metric("itm_Detail", "Checkout orders", detail), metric("itm_Total", "Project orders", projectTotal)]);
  await page.route(`**${api}`, (route) => {
    if (route.request().method() === "GET") return route.fallback();
    writes.push(route.request().postDataJSON());
    return route.fulfill({ status: 500, json: {} });
  });
  await page.getByRole("link", { name: "Open dashboard page" }).click();
  await expect(page).toHaveURL(/\/dashboards\/pg_Detail\?/);
  await expect(page.getByLabel("Time range", { exact: true })).toHaveValue("custom");
  await expect(page.getByRole("article", { name: "Checkout orders" }).getByText("11", { exact: true })).toBeVisible();
  await expect(page.getByText("This query cannot use the linked event field.")).toBeVisible();
  expect(requests).toEqual([{ ...detail, time: window, filters: [...detail.filters, scope, selection] }]);

  const linked = page.url();
  await page.getByRole("link", { name: "Clear drill-down" }).click();
  await expect(page).toHaveURL(`${base}/pg_Detail`);
  await expect(page.getByLabel("Time range", { exact: true })).toHaveValue("24h");
  await expect(page.getByRole("article", { name: "Checkout orders" }).getByText("94", { exact: true })).toBeVisible();
  await expect(page.getByRole("article", { name: "Project orders" }).getByText("270", { exact: true })).toBeVisible();
  expect(requests.slice(1)).toEqual(expect.arrayContaining([detail, projectTotal]));
  expect(writes).toEqual([]);

  await page.getByRole("navigation", { name: "Dashboard pages" }).getByRole("link", { name: "Orders", exact: true }).click();
  const plot = page.getByRole("region", { name: "Order trials", exact: true });
  await plot.getByRole("img").locator('svg path[fill="#0072b2"]').click();
  await expect(page).toHaveURL(linked);
  await expect(page.getByRole("article", { name: "Checkout orders" }).getByText("11", { exact: true })).toBeVisible();
  expect(requests.at(-1)).toEqual(requests[0]);

  const invalid = new URL(linked);
  invalid.searchParams.set("predicates", JSON.stringify([{ field: "project_id", op: "eq", value: "9" }]));
  const count = requests.length;
  await page.goto(invalid.href);
  await expect(page.getByText("Invalid drill-down link")).toBeVisible();
  expect(requests).toHaveLength(count);
});

test("loads selected deploy and parser annotations and keeps chart values when annotations fail", async ({ page }) => {
  const makeWindow = (from: bigint) => ({ from_ns: String(from), until_ns: "1795737600000000000" });
  const firstWindow = makeWindow(1795651200000000001n);
  const nextWindow = makeWindow(1795651200000000002n);
  const item = { id: "itm_Annotations", title: "Orders over time", primitive: "timeseries", ownership,
    layout: { w: 12, h: 5 }, config: { style: "line", annotations: ["parser_changes", "deploys"] },
    query: { kind: "series", source: event, measures: [total], time: { range: "7d", interval: "1h" } } };
  await page.route(`**${api}/query`, (route) => route.fulfill({ json: {
    ...grouped([{ bucket: "2026-11-26 15:00:00.000", period: 0, m0: "12" },
      { bucket: "2026-11-26 16:00:00.000", period: 0, m0: "19" }], ["orders"], []),
    window: route.request().postDataJSON().time.range === "7d" ? firstWindow : nextWindow,
  } }));
  const requested: { from: string | null; until: string | null; eventTypes: string | null; sources: string | null }[] = [];
  const commitSha = "4".repeat(40);
  const commitUrl = `https://github.com/example/checkout/commit/${commitSha}`;
  await page.route("**/v1/projects/42/annotations?*", (route) => {
    const params = new URL(route.request().url()).searchParams;
    requested.push({ from: params.get("from"), until: params.get("until"),
      eventTypes: params.get("event_types"), sources: params.get("sources") });
    if (requested.length > 1) return route.fulfill({ status: 503, json: {} });
    const annotation = { id: "pub_1", kind: "parser_changes", timestamp: "2026-11-26T15:30:00.123456Z",
      specVersion: 2, templateId: "tpl_Orders", eventTypes: [event.event], summary: "Parser published" };
    const deploy = { id: "deploys:1", kind: "deploys", timestamp: "2026-11-26T15:10:00.000000Z",
      release: "v2", service: "checkout", commitSha, commitUrl, origin: "deployment_status" };
    return route.fulfill({ json: { annotations: [annotation,
      { ...annotation, id: "pub_other", eventTypes: ["evt_Other"], summary: "Unrelated publication" },
      deploy, { ...deploy, id: "deploys:2", timestamp: "2026-11-26T15:15:00Z", origin: "push" },
      { id: "deploys:3", kind: "deploys", timestamp: "2026-11-26T15:50:00Z",
        release: "v3", service: "checkout", origin: "first_release_record" }], truncated: false } });
  });
  await openDashboard(page, [{ id: "pg_Annotations", title: "Orders",
    filter_bar: { controls: [{ primitive: "time_range", default: "7d" }] },
    sections: [{ id: "sec_Annotations", title: "Orders", items: [item.id] }] }], [item]);
  const annotations = page.getByRole("list", { name: "Annotations", exact: true });
  await expect(annotations.getByText("Parser published")).toBeVisible();
  await expect(annotations.getByText("Unrelated publication")).toHaveCount(0);
  await expect(annotations.getByRole("link", { name: "v2 (checkout)" })).toHaveAttribute("href", commitUrl);
  await expect(annotations.getByText("v3 (checkout)")).toBeVisible();
  await expect(annotations.getByRole("link", { name: "v3 (checkout)" })).toHaveCount(0);
  const chart = page.getByRole("img", { name: "Orders over time" });
  await expect(chart).toHaveAttribute("aria-description", /Parser published/);
  expect(requested).toEqual([{ from: "2026-11-26T00:00:00.000000001Z", until: "2026-11-27T00:00:00Z",
    eventTypes: event.event, sources: "deploys,parser_changes" }]);

  await page.getByLabel("Time range", { exact: true }).selectOption("24h");
  await expect(page.getByText("Annotations are unavailable.")).toBeVisible();
  await expect(annotations).toHaveCount(0);
  await expect(chart).toBeVisible();
  expect(requested.at(-1)?.from).toBe("2026-11-26T00:00:00.000000002Z");
});

test("plots saved dashboard incident spans and keeps the series when annotations fail", async ({ page }) => {
  const from = "2026-11-26T14:00:00Z";
  const until = "2026-11-26T18:00:00Z";
  const fromNs = BigInt(Date.parse(from)) * 1_000_000n;
  const untilNs = BigInt(Date.parse(until)) * 1_000_000n;
  const resolvedId = "81000000-0000-4000-8000-000000000001";
  const ongoingId = "81000000-0000-4000-8000-000000000002";
  const item = { id: "itm_Incidents", title: "Checkout over time", primitive: "timeseries", ownership,
    layout: { w: 12, h: 5 }, config: { style: "line", annotations: ["alerts", "deploys", "parser_changes"] },
    query: { kind: "series", source: event, measures: [total], time: { range: "7d", interval: "1h" } } };
  await page.route(`**${api}/query`, (route) => {
    const initial = route.request().postDataJSON().time.range === "7d";
    return route.fulfill({ json: {
      ...grouped([{ bucket: "2026-11-26 15:00:00.000", period: 0, m0: "12" },
        { bucket: "2026-11-26 16:00:00.000", period: 0, m0: "19" }], ["orders"], []),
      window: { from_ns: String(fromNs + (initial ? 1n : 2n)), until_ns: String(untilNs + 9n) },
    } });
  });
  const requested: URLSearchParams[] = [];
  await page.route("**/v1/projects/42/annotations?*", (route) => {
    requested.push(new URL(route.request().url()).searchParams);
    if (requested.length > 1) return route.fulfill({ status: 503, json: {} });
    const overlap = { id: `alerts:${resolvedId}`, kind: "alerts", ruleId: "alr_Checkout", ruleName: "Checkout spike",
      openedAt: "2026-11-26T13:00:00.123456Z", resolvedAt: "2026-11-26T15:30:00.123456Z",
      severity: "critical", eventTypes: [event.event], projectWide: false };
    return route.fulfill({ json: { truncated: false, annotations: [
      overlap,
      { ...overlap, id: `alerts:${ongoingId}`, ruleId: "alr_Project", ruleName: "Ingestion delayed",
        openedAt: "2026-11-26T16:30:00Z", resolvedAt: null, severity: "warning", eventTypes: [], projectWide: true },
      { ...overlap, id: "alerts:other", ruleName: "Other event", eventTypes: ["evt_Refund"] },
      { ...overlap, id: "alerts:test", ruleName: "Test incident", isTest: true },
      { id: "pub_1", kind: "parser_changes", timestamp: "2026-11-26T15:10:00Z",
        specVersion: 2, templateId: "tpl_Orders", eventTypes: [event.event], summary: "Parser published" },
      { id: "deploys:1", kind: "deploys", timestamp: "2026-11-26T15:20:00Z",
        release: "v2", service: "checkout", origin: "first_release_record" },
    ] } });
  });
  await openDashboard(page, [{ id: "pg_Incidents", title: "Checkout",
    filter_bar: { controls: [{ primitive: "time_range", default: "7d" }] },
    sections: [{ id: "sec_Incidents", title: "Checkout", items: [item.id] }] }], [item]);

  const annotations = page.getByRole("list", { name: "Annotations", exact: true });
  await expect(annotations.getByRole("link", { name: "Checkout spike (critical)" }))
    .toHaveAttribute("href", `/acme/storefront/alerts/incidents/${resolvedId}`);
  await expect(annotations.getByRole("link", { name: "Ingestion delayed (warning)" }))
    .toHaveAttribute("href", `/acme/storefront/alerts/incidents/${ongoingId}`);
  await expect(annotations.getByText(/Other event|Test incident/)).toHaveCount(0);
  expect(requested.map((params) => Object.fromEntries(params))).toEqual([{
    from: "2026-11-26T14:00:00.000000001Z", until: "2026-11-26T18:00:00.000000009Z",
    event_types: event.event, sources: "deploys,alerts,parser_changes",
  }]);

  const chart = page.getByRole("img", { name: item.title });
  const svg = chart.locator("svg");
  const resolved = svg.locator('path[fill="rgb(205,58,49)"][fill-opacity="0.16"]');
  const ongoing = svg.locator('path[fill="rgb(196,132,24)"][fill-opacity="0.16"]');
  await expect(resolved).toBeVisible();
  await expect(ongoing).toBeVisible();
  await expect(svg.getByText("Parser published")).toBeVisible();
  await expect(svg.getByText("v2 (checkout)")).toBeVisible();
  await expect(chart).toHaveAttribute("aria-description", /latest 19/);
  const plotWidth = (await svg.boundingBox())!.width - 68 - 20;
  const [resolvedBox, ongoingBox] = await Promise.all([resolved.boundingBox(), ongoing.boundingBox()]);
  expect(resolvedBox!.width / plotWidth).toBeCloseTo(0.375, 2);
  expect(ongoingBox!.width / plotWidth).toBeCloseTo(0.375, 2);
  expect((ongoingBox!.x - resolvedBox!.x) / plotWidth).toBeCloseTo(0.625, 2);

  await page.getByLabel("Time range", { exact: true }).selectOption("24h");
  await expect(page.getByText("Annotations are unavailable.")).toBeVisible();
  await expect(annotations).toHaveCount(0);
  await expect(resolved).toHaveCount(0);
  await expect(ongoing).toHaveCount(0);
  await expect(chart).toHaveAttribute("aria-description", /latest 19/);
  expect(requested.at(-1)?.get("from")).toBe("2026-11-26T14:00:00.000000002Z");
});

test("renders distribution counts and percentiles for both saved periods", async ({ page }) => {
  const query = {
    kind: "distribution", source: event, field: "fld_Basket",
    percentiles: ["p95", "p50"], buckets: 200, time: absolute,
  };
  const item = {
    id: "itm_Distribution", title: "Basket totals", primitive: "distribution", ownership,
    layout: { w: 12, h: 8 }, config: { format: "currency_usd" }, query,
  };
  await page.route(`**${api}/query`, (route) => {
    expect(route.request().postDataJSON()).toEqual(query);
    return route.fulfill({ json: {
      current: {
        row_count: "4", sample_count: "3", missing_count: "1",
        histogram: [[15, 30, 1.4], [30, 45, 1.6]], quantiles: [41.5, 23.75],
      },
      previous: {
        row_count: "1", sample_count: "1", missing_count: "0", histogram: [[10, 10, 1]], quantiles: [10, 10],
      },
      percentiles: [95, 50], queried_at_ms: measuredAt,
    } });
  });
  await openDashboard(page, [{
    id: "pg_Distribution", title: "Baskets", sections: [{ id: "sec_Basket", title: "Order values", items: [item.id] }],
  }], [item]);
  const card = page.getByRole("region", { name: "Basket totals" });
  const current = card.getByRole("region", { name: "Current period" });
  await expect(current.getByText("3 observations")).toBeVisible();
  await expect(current.getByText("1 record without a numeric value")).toBeVisible();
  await expect(current.getByText("$41.50")).toBeVisible();
  await expect(current.getByText("p95")).toBeVisible();
  const previous = card.getByRole("region", { name: "Previous period" });
  await expect(previous.getByText("1 observation", { exact: true })).toBeVisible();
  await expect(previous.getByRole("img", { name: "fld_Basket histogram" })).toBeVisible();
});

test("pages saved event rows and sorts signed integers without losing precision", async ({ page }) => {
  const time = { from: absolute.from, until: absolute.until };
  const sort = { field: "fld_Basket", direction: "desc" };
  const fields = ["ts", "event", "fld_Basket"];
  const query = { kind: "rows", source: event, fields, time, sort, limit: 100 };
  const item = {
    id: "itm_OrderRows", title: "Latest orders", primitive: "table", ownership, layout: { w: 12, h: 6 },
    config: { columns: [
      { key: "ts", label: "Time", format: "timestamp" },
      { key: "event", label: "Event" },
      { key: "fld_Basket", label: "Amount", format: "integer" },
    ] },
    query,
  };
  const largest = "9007199254740995";
  const smallest = "-9223372036854775808";
  const amounts = [largest, ...Array.from({ length: 50 }, (_, index) => String(50 - index)), smallest];
  const rows = amounts.map((value) => ({ ts: String(BigInt(measuredAt) * 1_000_000n), event: event.event, fld_Basket: value }));
  const requests: unknown[] = [];
  await page.route(`**${api}/query`, (route) => {
    requests.push(route.request().postDataJSON());
    return route.fulfill({ json: { rows, columns: fields, row_count: rows.length, sort, queried_at_ms: measuredAt } });
  });
  await openDashboard(page, [{
    id: "pg_RowTable", title: "Orders", sections: [{ id: "sec_Rows", title: "Order records", items: [item.id] }],
  }], [item]);
  const card = page.getByRole("region", { name: "Latest orders" });
  const table = card.getByRole("table", { name: "Latest orders" });
  await expect(table.getByRole("row")).toHaveCount(51);
  await expect(table.getByRole("row").nth(1)).toContainText(largest);
  await expect(table.getByRole("row").nth(1)).toContainText(new Date(measuredAt).toISOString());
  await expect(table.getByRole("columnheader", { name: "Amount" })).toHaveAttribute("aria-sort", "descending");
  await card.getByRole("button", { name: "Next page" }).click();
  await expect(card.getByRole("status")).toHaveText("Rows 51–52 of 52");
  await expect(table.getByRole("row")).toHaveCount(3);
  await expect(table.getByRole("cell", { name: smallest })).toBeVisible();
  await table.getByRole("button", { name: "Amount" }).click();
  await expect(table.getByRole("row").nth(1)).toContainText(smallest);
  await expect(card.getByRole("status")).toHaveText("Rows 1–50 of 52");
  expect(requests).toEqual([query]);
});

function logItem(id: string, title: string, query: object, live: boolean) {
  return {
    id, title, primitive: "log_stream", ownership, layout: { w: 6, h: 4 },
    config: { live, columns: ["ts", "event", "body"] }, query,
  };
}

const logApi = "/v1/projects/42/logs/query";
const logSocket = "**/v1/projects/42/logs/live";
const logTick = BigInt(measuredAt) * 1_000_000n + 17n;
function logRow(body: string, ns: bigint, sequence: string) {
  return {
    body, ts_ns: String(ns), rec_seq: sequence, env: "production", service: "checkout",
    release: "v1", severity: 17, template_id: "0", event_id: "9007199254740997",
  };
}

test("pages historical log tiles with the saved nanosecond window and cursor", async ({ page }) => {
  const cursor = { ts_ns: String(logTick), rec_seq: "18446744073709551615" };
  const time = { from_ns: String(logTick - 1n), until_ns: String(logTick + 1n) };
  const query = { kind: "logs", time, limit: 1, text: "checkout" };
  const item = logItem("itm_Historical", "Checkout history", query, false);
  const requests: object[] = [];
  await page.route(`**${logApi}*`, (route) => {
    expect(route.request().headers()["x-csrf-token"]).toBe("fixture-dashboard-csrf");
    const body = route.request().postDataJSON();
    requests.push(body);
    return body.page_after
      ? route.fulfill({ json: { rows: [logRow("Earlier checkout", logTick, "18446744073709551614")], next_cursor: null } })
      : route.fulfill({ json: { rows: [logRow("Latest checkout", logTick, cursor.rec_seq)], next_cursor: cursor,
        inspection: { sql: "SELECT body FROM bind.logs LIMIT {page_size:UInt64}", row_count: 1, cache_hit: false } } });
  });
  await openDashboard(page, [{
    id: "pg_Logs", title: "Logs", sections: [{ id: "sec_Logs", title: "Log history", items: [item.id] }],
  }], [item]);
  const panel = page.getByRole("region", { name: "Checkout history" });
  await expect(panel.getByText("Latest checkout")).toBeVisible();
  await expect(panel.getByRole("cell", { name: "9007199254740997" })).toBeVisible();
  await page.getByRole("button", { name: "Inspect Checkout history" }).click();
  const inspection = page.getByRole("dialog", { name: "Inspect: Checkout history" });
  await expect(inspection.getByText("SELECT body FROM bind.logs LIMIT {page_size:UInt64}")).toBeVisible();
  await expect(inspection.getByRole("cell", { name: cursor.rec_seq })).toBeVisible();
  await inspection.getByRole("button", { name: "Close inspect drawer" }).click();
  await panel.getByRole("button", { name: "Load older lines" }).click();
  await expect(panel.getByText("Earlier checkout")).toBeVisible();
  await expect(panel.getByText("End of range")).toBeVisible();
  const body = { kind: "logs", ...time, limit: 1, text: "checkout" };
  expect(requests).toEqual([body, { ...body, page_after: cursor }]);
});

test("multiplexes live log tiles on one socket and closes it when leaving the page", async ({ page }) => {
  const items = ["Orders", "Payments"].map((name) => logItem(`itm_${name}`, `${name} log`, {
    kind: "logs", time: { range: "1h" }, filters: [{ field: "service", op: "eq", value: name.toLowerCase() }],
  }, true));
  const history = new Map<string, bigint>();
  let releasePayments = () => {};
  const paymentsHistory = new Promise<void>((resolve) => { releasePayments = resolve; });
  await page.route(`**${logApi}*`, async (route) => {
    const body = route.request().postDataJSON();
    const service = String(body.filters[0].value);
    history.set(service, BigInt(body.until_ns));
    if (service === "payments") await paymentsHistory;
    await route.fulfill({ json: { rows: [logRow(`${service} history`, BigInt(body.until_ns) - 1n, "11")], next_cursor: null } });
  });
  let sockets = 0;
  let closed = 0;
  await page.routeWebSocket(logSocket, (socket) => {
    sockets += 1;
    socket.onClose(() => { closed += 1; });
    socket.onMessage((payload) => {
      const subscription = JSON.parse(String(payload));
      expect(subscription.type).toBe("dashboard_logs");
      expect(subscription.streams).toHaveLength(2);
      for (const stream of subscription.streams) {
        const service = String(stream.query.filters[0].value);
        const from = history.get(service);
        expect(from).toBeDefined();
        expect(stream.query.from_ns).toBe(String(from));
        const frame = JSON.stringify({
          type: "logs", item: stream.id, rows: [logRow(`${service} arrived`, BigInt(stream.query.from_ns) + 1n, "12")],
        });
        socket.send(frame);
        socket.send(frame);
      }
    });
  });
  await openDashboard(page, [
    { id: "pg_LiveLogs", title: "Live logs", sections: [{ id: "sec_Live", title: "Follow", items: items.map((item) => item.id) }] },
    { id: "pg_Another", title: "Another page", sections: [] },
  ], items);
  const orders = page.getByRole("region", { name: "Orders log" });
  const payments = page.getByRole("region", { name: "Payments log" });
  try {
    await expect(orders.getByText("orders history")).toBeVisible();
    expect(sockets).toBe(0);
  } finally {
    releasePayments();
  }
  await expect(orders.getByText("orders arrived")).toHaveCount(1);
  await expect(orders.getByText("payments arrived")).toHaveCount(0);
  await expect(payments.getByText("payments arrived")).toHaveCount(1);
  await expect(payments.getByText("orders arrived")).toHaveCount(0);
  expect(sockets).toBe(1);
  await page.getByRole("link", { name: "Another page" }).click();
  await expect.poll(() => closed).toBe(1);
});

test("continues an entity timeline in its exact window and preserves server order", async ({ page }) => {
  const window = { from_ns: "1795651200000000000", until_ns: "1795737600000000000" };
  const query = { kind: "entity_timeline", source: event, entity: "account", entity_value: "acct_Checkout",
    time: { from: absolute.from, until: absolute.until }, limit: 1, order: "desc" };
  const item = { id: "itm_Timeline", title: "Account events", primitive: "entity_timeline", ownership,
    layout: { w: 6, h: 4 }, config: { entity: "account" }, query };
  const first = { ts_ms: String(measuredAt), rec_seq: "18446744073709551615" };
  const second = { ts_ms: String(measuredAt), rec_seq: "18446744073709551614" };
  const requests: unknown[] = [];
  await page.route("**" + api + "/query", (route) => {
    requests.push(route.request().postDataJSON());
    const initial = requests.length === 1;
    const key = initial ? first : second;
    return route.fulfill({ json: {
      events: [{ ...key, event: event.event, name: "Order paid",
        service_name: initial ? "checkout" : "shipping", env: "production", release: "", severity: 9 }],
      next_cursor: initial ? first : null, window, queried_at_ms: measuredAt,
    } });
  });
  await openDashboard(page, [{ id: "pg_Events", title: "Events",
    sections: [{ id: "sec_Timeline", title: "Account", items: [item.id] }] }], [item]);
  const card = page.getByRole("region", { name: "Account events" });
  const rows = card.getByRole("list", { name: "Events in time order" }).getByRole("listitem");
  await expect(rows).toHaveCount(1);
  await expect(rows.first()).toContainText(first.rec_seq);
  await expect(rows.first()).toContainText("checkout");
  await page.getByRole("button", { name: "Load more events" }).click();
  await expect(rows).toHaveCount(2);
  await expect(rows.nth(0)).toContainText(first.rec_seq);
  await expect(rows.nth(1)).toContainText(second.rec_seq);
  await expect(rows.nth(1)).toContainText("shipping");
  await expect(page.getByRole("button", { name: "Load more events" })).toHaveCount(0);
  expect(requests).toEqual([query, { query: { ...query, time: window }, page_after: first }]);
});

test("renders observed zero retention separately from future cells and shows the previous period", async ({ page }) => {
  const query = { kind: "retention", source: event, entity: "account", cohort: event,
    return: event, period: "hour", periods: 3, time: absolute };
  const item = { id: "itm_Retention", title: "Hourly account retention", primitive: "retention", ownership,
    layout: { w: 12, h: 5 }, config: { period: "hour", periods_shown: 3 }, query };
  await page.route("**" + api + "/query", (route) => {
    expect(route.request().postDataJSON()).toEqual(query);
    return route.fulfill({ json: {
      current: [
        { cohort_start: "2026-11-26 15:00:00.000", period_index: "0", cohort_size: "2", returning_entities: "0" },
        { cohort_start: "2026-11-26 15:00:00.000", period_index: "1", cohort_size: "2", returning_entities: "1" },
      ],
      previous: [{ cohort_start: "2026-11-25 15:00:00.000", period_index: "0", cohort_size: "3", returning_entities: "3" }],
      queried_at_ms: measuredAt,
    } });
  });
  await openDashboard(page, [{ id: "pg_Retention", title: "Retention",
    sections: [{ id: "sec_Cohorts", title: "Cohorts", items: [item.id] }] }], [item]);
  const grid = page.getByRole("region", { name: "Retention cohort grid", exact: true });
  await expect(grid.getByRole("columnheader", { name: "hour 2" })).toBeVisible();
  await expect(grid.getByRole("rowheader", { name: "2026-11-26 15:00 UTC" })).toBeVisible();
  await expect(grid.getByRole("cell", { name: "0%", exact: true })).toBeVisible();
  await expect(grid.getByRole("cell", { name: "50%", exact: true })).toBeVisible();
  await expect(grid.getByRole("cell", { name: "Not available", exact: true })).toHaveText("—");
  const previous = page.getByRole("region", { name: "Previous retention cohort grid" });
  await expect(previous.getByRole("cell", { name: "100%", exact: true })).toBeVisible();
  await expect(previous.getByText("Previous period · Returning accounts by hour")).toBeVisible();
});

test("renders grouped funnel conversions and their previous period", async ({ page }) => {
  const query = { kind: "funnel", source: event, entity: "account", window: "30m", time: absolute,
    steps: [{ ...event, label: "Started" }, { ...event, label: "Finished" }], group_by: ["env"] };
  const item = { id: "itm_Funnel", title: "Checkout conversion", primitive: "funnel", ownership,
    layout: { w: 12, h: 6 }, config: { window: "7d", breakdown: "env" }, query };
  await page.route("**" + api + "/query", (route) => {
    expect(route.request().postDataJSON()).toEqual(query);
    return route.fulfill({ json: {
      steps: ["Started", "Finished"], group_by: ["env"],
      current: [
        { d0: "production", step: "1", entities: "20" }, { d0: "production", step: "2", entities: "10" },
        { d0: null, step: "1", entities: "1" }, { d0: null, step: "2", entities: "0" },
      ],
      previous: [{ d0: "production", step: "1", entities: "10" }, { d0: "production", step: "2", entities: "5" }],
      queried_at_ms: measuredAt,
    } });
  });
  await openDashboard(page, [{ id: "pg_Conversions", title: "Conversion",
    sections: [{ id: "sec_Funnel", title: "Checkout", items: [item.id] }] }], [item]);
  const card = page.getByRole("region", { name: "Checkout conversion" });
  await expect(card.getByText("Conversion window · 30m")).toBeVisible();
  const prior = card.getByRole("region", { name: "Previous funnel" });
  await expect(prior.getByRole("region", { name: "production" }).getByRole("listitem").nth(1)).toContainText("5");
  const current = card.getByRole("region", { name: "production" }).first();
  await expect(current.getByRole("listitem").nth(0)).toContainText("Started");
  await expect(current.getByRole("listitem").nth(1)).toContainText("50% of previous");
  await expect(card.getByRole("region", { name: "(missing)" }).getByRole("listitem").nth(1)).toContainText("0% of previous");
});

test("drills from an exact entity ranking into its scoped timeline", async ({ page }) => {
  const identity = "acct_雪";
  const entity = "ent_Customer";
  const filters = [{ field: "env", op: "eq", value: "production" },
    { field: "fld_Trial", op: "eq", value: true }];
  const window = { from_ns: "1795651200000000001", until_ns: "1795737600000000000" };
  const query = { kind: "entities", source: event, entity, time: absolute, filters,
    measures: [{ name: "amount", agg: "sum", field: "fld_Amount" }] };
  const item = { id: "itm_Ranks", title: "Ranked customers", primitive: "entity_list", ownership,
    layout: { w: 12, h: 4 }, config: { entity, columns: [{ key: "amount", format: "integer", label: "Amount" }],
      row_link: { to: "entity_timeline", entity, filters_from: ["time", "filters"] } }, query };
  const posted: unknown[] = [];
  await page.route("**" + api + "/query", (route) => {
    const body = route.request().postDataJSON();
    posted.push(body);
    if (body.kind === "entities") {
      return route.fulfill({ json: {
        rows: [
          { entity_value: identity, first_seen: "2026-11-26 15:30:00.000", last_seen: "2026-11-26 15:30:00.000",
            m0: "9007199254740997", pm0: "3" },
          { entity_value: "acct_b", first_seen: "2026-11-26 15:30:00.001", last_seen: "2026-11-26 15:30:00.001",
            m0: "1", pm0: null },
        ], measures: ["amount"], compared: true, window, queried_at_ms: measuredAt,
      } });
    }
    return route.fulfill({ json: {
      events: [{ event: event.event, name: "Order paid", ts_ms: String(measuredAt), rec_seq: "18446744073709551615",
        env: "production", service_name: "checkout", release: "", severity: 9 }],
      next_cursor: null, window, queried_at_ms: measuredAt,
    } });
  });
  await openDashboard(page, [{ id: "pg_Ranks", title: "Customers",
    sections: [{ id: "sec_Ranks", title: "Ranking", items: [item.id] }] }], [item]);
  const table = page.getByRole("table");
  await expect(table.getByText("9,007,199,254,740,997", { exact: false })).toBeVisible();
  await expect(table.getByText("Previous 3", { exact: true })).toBeVisible();
  await expect(table.getByText("Previous —", { exact: true })).toBeVisible();
  await table.getByRole("link", { name: identity, exact: true }).click();
  await expect(page.getByRole("heading", { name: "Entity timeline" })).toBeVisible();
  await expect(page.getByRole("list", { name: "Events in time order" }).getByText("Order paid")).toBeVisible();
  expect(posted).toEqual([query, { kind: "entity_timeline", entity, entity_value: identity,
    source: { events: [event.event] }, time: window, order: "desc", filters }]);

  const invalid = new URL(page.url());
  invalid.searchParams.set("predicates", JSON.stringify([{ field: "project_id", op: "eq", value: "9" }]));
  await page.goto(invalid.href);
  await expect(page.getByText("Invalid timeline link")).toBeVisible();
  expect(posted).toHaveLength(2);
});

test("limits live requests and waits for offscreen items", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 720 });
  const items = Array.from({ length: 9 }, (_, index) => metric(`itm_Tile${index}`, `Tile ${index}`, {
    kind: "scalar", source: event, measures: [{ name: `tile_${index}`, agg: "count" }],
  }));
  const spacer = { id: "itm_Static", title: "Notes", primitive: "note", ownership,
    config: { text: "A note about the reporting window." }, layout: { w: 12, h: 12 } };
  const started: string[] = [];
  let highest = 0;
  let inFlight = 0;
  let release = () => {};
  const held = new Promise<void>((resolve) => { release = resolve; });
  await page.route(`**${api}/query`, async (route) => {
    const query = route.request().postDataJSON();
    const name = String(query.measures[0].name);
    started.push(name);
    inFlight += 1;
    highest = Math.max(highest, inFlight);
    await held;
    inFlight -= 1;
    await route.fulfill({ json: { current: { [name]: "42" }, previous: null, queried_at_ms: measuredAt } });
  });
  try {
    await openDashboard(page, [{
      id: "pg_Loads", title: "Load order", sections: [
        { id: "sec_Visible", title: "First", items: items.slice(0, 8).map((item) => item.id) },
        { id: "sec_Notes", title: "Notes", items: [spacer.id] },
        { id: "sec_Later", title: "Later", items: ["itm_Tile8"] },
      ],
    }], [...items, spacer]);
    await expect.poll(() => started.length).toBe(6);
    expect(started).toEqual(Array.from({ length: 6 }, (_, index) => `tile_${index}`));
    release();
    await expect(page.getByRole("article", { name: "Tile 7", exact: true }).getByText("42", { exact: true })).toBeVisible();
    expect(highest).toBe(6);
    expect(started).toHaveLength(8);
    const later = page.getByRole("article", { name: "Tile 8", exact: true });
    await later.scrollIntoViewIfNeeded();
    await expect(later.getByText("42", { exact: true })).toBeVisible();
    expect(started.at(-1)).toBe("tile_8");
  } finally {
    release();
  }
});
