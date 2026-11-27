import { expect, test, type Locator, type Page } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

const base = "/acme/storefront/dashboards";
const api = "/v1/projects/42/dashboard";
const logs = "/v1/projects/42/logs/query";
const bucketZero = BigInt(Date.UTC(2026, 10, 26)) * 1_000_000n;
const barWindow = bounds(0n, 120_000_000_000n);
const seriesWindow = bounds(10_000_000_001n, 790_000_000_007n);
const scope = { field: "env", op: "eq", value: "production" };
const services = { field: "service", op: "in", value: ["checkout", "orders"] };
const filters = [services, scope];
const measure = { name: "events", agg: "count" };
const item = {
  id: "itm_ChartDrill", title: "Events by service", ownership: { origin: "user", pinned: false, user_modified: [] },
  layout: { w: 12, h: 5 }, link: { to: "logs", filters_from: ["time", "scope", "group"] },
};

test.use({ baseURL: REAL_API_URL, locale: "en-US", timezoneId: "UTC", colorScheme: "light" });

function bounds(from: bigint, until: bigint) {
  return { from_ns: String(bucketZero + from), until_ns: String(bucketZero + until) };
}

async function openDashboard(page: Page, chart: object, wire: {
  rows: object[];
  window: ReturnType<typeof bounds>;
  interval_seconds?: number | null;
}) {
  const requests: unknown[] = [];
  const posts: unknown[] = [];
  await page.route("**/v1/session", (route) => route.fulfill({ json: {
    user: { id: "demo", name: "Demo", email: "demo@example.test" },
    orgs: [{ id: "org-acme", slug: "acme", name: "Acme",
      projects: [{ id: "42", slug: "storefront", name: "Storefront" }] }],
    csrf_token: "chart-drill-csrf",
  } }));
  await page.route(`**${api}`, (route) => route.fulfill({ json: {
    revision: "1", snapshot: { spec_version: 1, items: [chart], pages: [{
      id: "pg_ChartDrill", title: "Events",
      filter_bar: { controls: [{ primitive: "scope_filter", default: { env: "production" } }] },
      sections: [{ id: "sec_ChartDrill", title: "Charts", items: [item.id] }],
    }] },
  } }));
  await page.route(`**${api}/query`, (route) => {
    requests.push(route.request().postDataJSON());
    return route.fulfill({ json: {
      ...wire, row_count: wire.rows.length, measures: [measure.name], group_by: ["service"],
      queried_at_ms: Number(BigInt(wire.window.until_ns) / 1_000_000n) + 2_000,
    } });
  });
  await page.route(`**${logs}`, (route) => {
    posts.push(route.request().postDataJSON());
    return route.fulfill({ json: { rows: [], next_cursor: null } });
  });
  await page.goto(base);
  const card = page.getByRole("region", { name: item.title });
  await expect(card.getByRole("img", { name: item.title }).locator("svg")).toBeVisible();
  return { card, requests, posts };
}

function logsRequest(service: string, range: ReturnType<typeof bounds>) {
  return { kind: "logs", ...range, limit: 200, filters: [{ field: "service", op: "eq", value: service }, scope] };
}

async function selectByKeyboard(card: Locator, linkName: string) {
  const disclosure = card.locator("summary");
  await expect(disclosure).toHaveText("Drill down");
  await disclosure.focus();
  await disclosure.press("Enter");
  const link = card.getByRole("link", { name: linkName, exact: true });
  await expect(link).toBeVisible();
  await link.focus();
  await link.press("Enter");
}

test("opens the exact saved bar group from SVG and keyboard, skipping Other and missing groups", async ({ page }) => {
  const query = { kind: "breakdown", source: { scope: "project" }, group_by: ["service"], measures: [measure],
    time: { range: "2m" }, filters: [services] };
  const chart = { ...item, primitive: "bar", config: { orientation: "horizontal", other_bucket: true }, query };
  const { card, requests, posts } = await openDashboard(page, chart, { window: barWindow, interval_seconds: null, rows: [
    { d0: "checkout", m0: "12", period: 0, is_other: false },
    { d0: "orders", m0: "9", period: 0, is_other: false },
    { d0: null, m0: "7", period: 0, is_other: false },
    { d0: null, m0: "3", period: 0, is_other: true },
  ] });
  expect(requests).toEqual([{ ...query, filters }]);

  const marks = card.locator('svg path[fill="#0072b2"]');
  await expect(marks).toHaveCount(4);
  await marks.nth(2).click();
  await marks.nth(3).click();
  await expect(page).toHaveURL(`${REAL_API_URL}${base}`);
  expect(posts).toEqual([]);

  await card.locator("summary").click();
  await expect(card.getByRole("link")).toHaveText(["Open logs · checkout", "Open logs · orders"]);
  await marks.first().click();
  await expect(page).toHaveURL(/\/acme\/storefront\/logs\?/);
  await expect.poll(() => posts).toEqual([logsRequest("checkout", barWindow)]);

  await page.goto(base);
  await selectByKeyboard(card, "Open logs · orders");
  await expect.poll(() => posts).toEqual([logsRequest("checkout", barWindow), logsRequest("orders", barWindow)]);
});

const first = "2026-11-26 00:00:00.000000000";
const middle = "2026-11-26 00:01:00.000000000";
const last = "2026-11-26 00:13:00.000000000";
const seriesRows = [
  { bucket: last, g0: "checkout", m0: "13", period: 0 },
  { bucket: first, g0: "checkout", m0: "10", period: 0 },
  { bucket: middle, g0: "checkout", m0: null, period: 0 },
  { bucket: first, g0: "orders", m0: "8", period: 1 },
  { bucket: last, g0: "orders", m0: "6", period: 1 },
  { bucket: middle, g0: null, m0: "4", period: 1 },
];

for (const style of ["line", "bar"]) {
  test(`maps saved ${style} series to clipped current and previous buckets`, async ({ page }) => {
    const query = { kind: "series", source: { scope: "project" }, group_by: ["service"], measures: [measure],
      time: { ...seriesWindow, compare: "previous_period" }, filters: [services] };
    const chart = { ...item, primitive: "timeseries", config: { style, stack: style === "bar" }, query };
    const { card, requests, posts } = await openDashboard(page, chart, {
      window: seriesWindow, rows: seriesRows, interval_seconds: 60,
    });
    expect(requests).toEqual([{ ...query, filters }]);

    const currentFirst = logsRequest("checkout", bounds(10_000_000_001n, 60_000_000_000n));
    const previousLast = logsRequest("orders", bounds(-6n, 10_000_000_001n));
    const currentLast = logsRequest("checkout", bounds(780_000_000_000n, 790_000_000_007n));
    const previousFirst = logsRequest("orders", bounds(-770_000_000_005n, -720_000_000_006n));

    const marks = (color: string) => card.getByRole("img").locator(style === "bar"
      ? `svg path[fill="${color}"]:not([transform])` : `svg path[stroke="${color}"][transform]`);
    await expect(marks("#b34f00")).toHaveCount(2);
    await expect(marks("#007b56")).toHaveCount(1);
    await marks("#007b56").click();
    await expect(page).toHaveURL(`${REAL_API_URL}${base}`);
    expect(posts).toEqual([]);

    await card.locator("summary").click();
    await expect(card.getByRole("link")).toHaveText([
      "Open logs · events · checkout · 2026-11-26T00:00:10.000000001Z",
      "Open logs · events · checkout · 2026-11-26T00:13:00Z",
      "Open logs · events · orders (previous) · 2026-11-25T23:47:09.999999995Z",
      "Open logs · events · orders (previous) · 2026-11-25T23:59:59.999999994Z",
    ]);
    await marks("#b34f00").last().click();
    await expect.poll(() => posts).toEqual([previousLast]);

    await page.goto(base);
    await marks("#0072b2").last().click();
    await expect.poll(() => posts).toEqual([previousLast, currentLast]);

    await page.goto(base);
    await selectByKeyboard(card, "Open logs · events · checkout · 2026-11-26T00:00:10.000000001Z");
    await expect.poll(() => posts).toEqual([previousLast, currentLast, currentFirst]);

    await page.goto(base);
    await selectByKeyboard(card, "Open logs · events · orders (previous) · 2026-11-25T23:47:09.999999995Z");
    await expect.poll(() => posts).toEqual([previousLast, currentLast, currentFirst, previousFirst]);
  });
}

test("keeps a legacy series visible when its exact bucket width is unavailable", async ({ page }) => {
  const query = { kind: "series", source: { scope: "project" }, group_by: ["service"], measures: [measure],
    time: { ...seriesWindow, interval: "1m" }, filters: [services] };
  const chart = { ...item, primitive: "timeseries", config: { style: "line" }, query };
  const { card, posts } = await openDashboard(page, chart, {
    window: seriesWindow, rows: [{ bucket: first, g0: "checkout", m0: "10", period: 0 }],
  });

  await card.locator('svg path[stroke="#0072b2"][transform]').click();
  await expect(card.locator("summary")).toHaveCount(0);
  await expect(page).toHaveURL(`${REAL_API_URL}${base}`);
  expect(posts).toEqual([]);
});
