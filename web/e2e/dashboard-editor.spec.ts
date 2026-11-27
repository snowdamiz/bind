import { expect, test, type Page } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

const base = "/acme/storefront/dashboards";
const api = "/v1/projects/42/dashboard";
const catalog = {
  events: [{ id: "evt_Orders", name: "orders", label: "Orders", fields: [
    { id: "fld_Total", name: "total", label: "Order total", type: "money" },
    { id: "fld_Legacy", name: "legacy", label: "Legacy total", type: "number", retired: true },
  ] }],
  entities: [],
  alertRules: [],
};

test.use({ baseURL: REAL_API_URL, locale: "en-US", timezoneId: "UTC" });
test.beforeEach(async ({ page }) => {
  await page.route("**/v1/session", (route) => route.fulfill({ json: {
    user: { id: "demo", name: "Demo", email: "demo@example.test" },
    orgs: [{ id: "org-acme", slug: "acme", name: "Acme",
      projects: [{ id: "42", slug: "storefront", name: "Storefront" }] }],
    csrf_token: "dashboard-csrf",
  } }));
});

async function createOrdersPage(page: Page) {
  await page.getByRole("button", { name: "Create first page" }).click();
  const form = page.getByRole("dialog", { name: "Create page" });
  await form.getByLabel("Page title").fill("Sales review");
  await form.getByLabel("First section title").fill("Revenue");
  await form.getByLabel(/Pin this page/).check();
  await form.getByRole("button", { name: "Create page" }).click();

  await page.getByRole("region", { name: "Revenue" }).getByRole("button", { name: "Add item", exact: true }).click();
  const item = page.getByRole("dialog", { name: "Add item to Revenue" });
  await item.getByLabel("Item title").fill("Gross revenue");
  await item.getByLabel("Primitive").selectOption("metric_tile");
  await item.getByLabel("Source").selectOption("evt_Orders");
  await item.getByLabel("Aggregation").selectOption("sum");
  expect(await item.getByRole("option", { name: "Legacy total", exact: true }).count()).toBe(0);
  await item.getByLabel(/Field/).selectOption("fld_Total");
  await item.getByLabel("Number format").selectOption("currency_usd");
  await item.getByRole("button", { name: "Add item" }).click();
  await expect(item).toHaveCount(0);
}

test("builds and publishes a page and fences saves against the exact revision", async ({ page }) => {
  const first = "9007199254740993";
  const competing = "9007199254740994";
  const next = "9007199254740995";
  type SavedItem = { id: string; title: string; query: { measures: { name: string }[] } };
  type Snapshot = { spec_version: 1; pages: { id: string; title: string }[]; items: SavedItem[] };
  let revision: string | null = null;
  let snapshot: Snapshot = { spec_version: 1, pages: [], items: [] };
  const expectations: (string | null)[] = [];
  await page.route(`**${api}/catalog`, (route) => route.fulfill({ json: catalog }));
  await page.route(`**${api}`, (route) => {
    const request = route.request();
    if (request.method() === "GET") return route.fulfill({ json: { revision, can_edit: true, snapshot } });

    expect(request.headers()["x-csrf-token"]).toBe("dashboard-csrf");
    const { expected_revision, snapshot: draft } = request.postDataJSON();
    expect(Object.keys(request.postDataJSON()).sort()).toEqual(["expected_revision", "snapshot"]);
    expectations.push(expected_revision);
    if (expected_revision !== revision) {
      return route.fulfill({ status: 409, json: {
        error: { code: "dashboard_save_stale_head", message: "The dashboard changed during editing." },
      } });
    }
    revision = revision === null ? first : next;
    snapshot = draft;
    return route.fulfill({ json: { revision } });
  });
  await page.route(`**${api}/query`, (route) => {
    const measure = snapshot.items[0]?.query.measures[0]?.name ?? "value";
    return route.fulfill({ json: { current: { [measure]: "246.5" }, previous: null, queried_at_ms: Date.now() } });
  });

  await page.goto(base);
  await page.getByRole("link", { name: "Edit dashboard" }).click();
  await expect(page).toHaveURL(`${base}/edit`);
  await createOrdersPage(page);
  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.locator("[data-save-status=saved]")).toContainText(first);
  expect(expectations).toEqual([null]);
  await page.getByRole("link", { name: "View dashboard" }).click();
  await expect(page).toHaveURL(`${base}/${snapshot.pages[0]?.id}`);
  await expect(page.getByRole("article", { name: "Gross revenue" }).getByText("$246.50")).toBeVisible();

  await page.getByRole("link", { name: "Edit dashboard" }).click();
  await page.getByRole("button", { name: "Edit Gross revenue" }).click();
  const form = page.getByRole("dialog", { name: "Edit item" });
  await form.getByLabel("Item title").fill("Adjusted revenue");
  await form.getByRole("button", { name: "Update item" }).click();
  page.once("dialog", (dialog) => dialog.dismiss());
  await page.getByRole("link", { name: "View dashboard" }).click();
  await expect(page).toHaveURL(`${base}/${snapshot.pages[0]?.id}/edit`);
  revision = competing;
  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.getByText(`Revision conflict (server is at revision ${competing})`)).toBeVisible();
  expect(snapshot.items[0]?.title).toBe("Gross revenue");
  await page.getByRole("button", { name: `Save my changes over Rev ${competing}` }).click();
  await expect(page.locator("[data-save-status=saved]")).toContainText(next);
  expect(expectations).toEqual([null, first, competing]);
  await page.getByRole("link", { name: "View dashboard" }).click();
  await page.reload();
  await expect(page.getByRole("article", { name: "Adjusted revenue" })).toBeVisible();
});

test("a viewer sees the dashboard without edit controls and cannot open the editor directly", async ({ page }) => {
  await page.route(`**${api}`, (route) => route.fulfill({ json: {
    can_edit: false, revision: null, snapshot: { spec_version: 1, pages: [], items: [] },
  } }));
  await page.route(`**${api}/catalog`, (route) => route.fulfill({ status: 403, json: {
    error: { code: "dashboard_edit_denied", message: "You do not have permission to edit this dashboard." },
  } }));
  await page.goto(base);
  await expect(page.getByRole("heading", { name: "No dashboard pages yet" })).toBeVisible();
  await expect(page.getByRole("link", { name: "Edit dashboard" })).toHaveCount(0);
  await page.goto(`${base}/edit`);
  await expect(page.getByText("You do not have permission to edit this dashboard.")).toBeVisible();
  await expect(page.getByRole("button", { name: "Save revision" })).toHaveCount(0);
});

test("editing an existing item and page preserves saved settings outside the form", async ({ page }) => {
  const ownership = { origin: "user", pinned: false, user_modified: [] };
  const query = {
    kind: "scalar",
    source: { event: "evt_Orders" },
    measures: [{ name: "revenue", agg: "sum", field: "fld_Total" }, { name: "orders", agg: "count" }],
    filters: [{ field: "env", op: "eq", value: "production" }],
    time: { from: "2026-11-25T00:00:00Z", until: "2026-11-26T00:00:00Z" },
  };
  const scope = { primitive: "scope_filter", default: { env: ["production", "staging"], service: "checkout" } };
  await page.route(`**${api}/catalog`, (route) => route.fulfill({ json: catalog }));
  await page.route(`**${api}`, (route) => {
    if (route.request().method() === "GET") {
      return route.fulfill({ json: { revision: "1", can_edit: true, snapshot: {
        spec_version: 1,
        pages: [{ id: "pg_Sales", title: "Sales", order: 0, ownership, filter_bar: { controls: [scope] },
          sections: [{ id: "sec_Revenue", title: "Revenue", items: ["itm_Revenue"] }] }],
        items: [{ id: "itm_Revenue", title: "Gross revenue", primitive: "metric_tile", ownership,
          layout: { w: 4, h: 2 }, query, config: { format: "currency_eur", compare: "none" } }],
      } } });
    }
    const { snapshot } = route.request().postDataJSON();
    expect(snapshot.pages[0].title).toBe("Storefront sales");
    expect(snapshot.pages[0].filter_bar.controls).toEqual([scope]);
    expect(snapshot.items[0].config.format).toBe("currency_eur");
    expect(snapshot.items[0].query).toEqual({
      ...query, measures: [{ ...query.measures[0], agg: "avg" }, query.measures[1]],
    });
    return route.fulfill({ json: { revision: "2" } });
  });
  await page.goto(`${base}/pg_Sales/edit`);
  await page.getByRole("button", { name: "Page settings" }).click();
  const editPage = page.getByRole("dialog", { name: "Edit page" });
  await editPage.getByLabel("Page title").fill("Storefront sales");
  await editPage.getByRole("button", { name: "Save page" }).click();
  await page.getByRole("button", { name: "Edit Gross revenue" }).click();
  const editItem = page.getByRole("dialog", { name: "Edit item" });
  await editItem.getByLabel("Aggregation").selectOption("avg");
  await editItem.getByRole("button", { name: "Update item" }).click();
  await expect(editItem).toHaveCount(0);
  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.locator("[data-save-status=saved]")).toContainText("2");
});
