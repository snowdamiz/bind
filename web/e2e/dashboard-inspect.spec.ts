import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";

const URL = "/fixture/primitives/inspect/index.html";

const ALL_PRIMITIVES = [
  { primitive: "metric_tile", title: "Daily revenue", queryLabel: "Query IR", creator: "Dashboard agent" },
  { primitive: "timeseries", title: "Revenue per hour", queryLabel: "Query IR", creator: "Dashboard agent", capped: true },
  { primitive: "bar", title: "Requests by service", queryLabel: "Query IR", creator: "Dashboard agent" },
  { primitive: "funnel", title: "Checkout conversion", queryLabel: "Query IR", creator: "Dashboard agent" },
  { primitive: "retention", title: "Weekly actor retention", queryLabel: "Query IR", creator: "Dashboard agent" },
  { primitive: "distribution", title: "Checkout latency distribution", queryLabel: "Query IR", creator: "Dashboard agent" },
  { primitive: "heatmap", title: "Traffic by hour and weekday", queryLabel: "Query IR", creator: "Chat" },
  { primitive: "table", title: "Service breakdown table", queryLabel: "Query IR", creator: "Dashboard agent" },
  { primitive: "log_stream", title: "Recent checkout logs", queryLabel: "Query IR", creator: "User" },
  { primitive: "entity_list", title: "Top accounts by revenue", queryLabel: "Query IR", creator: "Dashboard agent" },
  { primitive: "entity_timeline", title: "Account activity timeline", queryLabel: "Query IR", creator: "User" },
  { primitive: "alert_list", title: "Active checkout incidents", queryLabel: "Alert rule filter", creator: "System" },
  { primitive: "note", title: "Release summary note", queryLabel: "Query IR (scalar bindings)", creator: "Dashboard agent" },
] as const;

async function expectNoAxeViolations(page: Page) {
  const { violations } = await new AxeBuilder({ page })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"])
    .analyze();
  expect(
    violations.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`),
  ).toEqual([]);
}

test("inspect drawer shows IR, visible SQL, 10 sample rows, provenance and freshness for all 13 primitives", async ({
  page,
}) => {
  await page.emulateMedia({ colorScheme: "light" });
  await page.goto(URL);

  for (const entry of ALL_PRIMITIVES) {
    const trigger = page.getByRole("button", { name: `Inspect ${entry.title}`, exact: true });
    await trigger.click();

    const dialog = page.getByRole("dialog", { name: `Inspect: ${entry.title}` });
    await expect(dialog).toBeVisible();
    await expect(dialog).toHaveAttribute("data-primitive", entry.primitive);

    // Freshness & execution metadata
    await expect(dialog.getByText("Nov 26, 2026 14:20:00 UTC")).toBeVisible();
    await expect(dialog.getByText("5 minutes ago")).toBeVisible();

    // Query IR (or bindings / alert rule filter) is visible
    const queryFigure = dialog.locator("figure").filter({ hasText: entry.queryLabel }).first();
    await expect(queryFigure).toBeVisible();
    await expect(queryFigure.locator("pre code")).not.toBeEmpty();

    // Compiled SQL is immediately visible
    const sqlFigure = dialog.locator("figure").filter({ hasText: "Compiled SQL" }).first();
    await expect(sqlFigure).toBeVisible();
    await expect(sqlFigure.locator("pre code")).toContainText("SELECT");

    // Exactly 10 sample rows rendered in the sample table
    const sampleRegion = dialog.getByRole("region", { name: "Sample rows table" });
    await expect(sampleRegion).toBeVisible();
    await expect(sampleRegion.locator("tbody tr")).toHaveCount(10);
    if ("capped" in entry && entry.capped) {
      await expect(dialog.getByTestId("inspect-sample-count")).toContainText("10 rows (capped from 12)");
    } else {
      await expect(dialog.getByTestId("inspect-sample-count")).toHaveText("10 rows");
    }

    // Provenance creator and reason are visible
    await expect(dialog.getByText(entry.creator, { exact: true }).first()).toBeVisible();
    await expect(dialog.getByText("Why", { exact: true })).toBeVisible();

    // Close via Escape and verify focus returns to trigger button
    await page.keyboard.press("Escape");
    await expect(dialog).toHaveCount(0);
    await expect(trigger).toBeFocused();
  }
});

test("typed drill-down destinations resolve logs, entity_timeline, and dashboard page links", async ({
  page,
}) => {
  await page.emulateMedia({ colorScheme: "light" });
  await page.goto(URL);

  // 1. Table row drill-down -> filtered log_stream
  const tablePanel = page.getByRole("region", { name: "Service breakdown table" });
  await tablePanel.getByRole("button", { name: "Open billing logs" }).click();
  await expect(page.getByTestId("drilldown-kind")).toHaveText("logs");
  await expect(page.getByTestId("drilldown-href")).toHaveText(
    "/acme/storefront/logs?range=24h&f=env%3Aeq%3Aproduction&f=service%3Aeq%3Abilling",
  );

  // 2. EntityList row drill-down -> entity_timeline (and unauthorized entity is plain text)
  const entityPanel = page.getByRole("region", { name: "Top accounts by revenue" });
  await expect(entityPanel.getByRole("link", { name: "acct_restricted" })).toHaveCount(0);
  await entityPanel.getByRole("link", { name: "acct_acme" }).click();
  await expect(page.getByTestId("drilldown-kind")).toHaveText("entity_timeline");
  await expect(page.getByTestId("drilldown-href")).toHaveText(
    "/acme/storefront/events/entities/account/acct_acme?range=7d&f=env%3Aeq%3Aproduction",
  );

  // 3. Bar chart drill-down -> dashboard page
  const barShell = page.locator('[data-primitive="bar"]');
  await barShell.getByRole("link", { name: "Open dashboard page pg_01JDA0V002" }).click();
  await expect(page.getByTestId("drilldown-kind")).toHaveText("page");
  await expect(page.getByTestId("drilldown-href")).toHaveText(
    "/acme/storefront/dashboards/pg_01JDA0V002?range=24h&f=env%3Aeq%3Aproduction&f=service%3Aeq%3Acheckout",
  );

  // 4. Drill-down and actions from inside the Inspect drawer
  await page.getByRole("button", { name: "Inspect Revenue per hour", exact: true }).click();
  const dialog = page.getByRole("dialog", { name: "Inspect: Revenue per hour" });
  await dialog.getByRole("link", { name: /Open logs for service = checkout/ }).click();
  await expect(page.getByTestId("drilldown-kind")).toHaveText("logs");
  await expect(page.getByTestId("drilldown-href")).toHaveText(
    "/acme/storefront/logs?range=6h&f=env%3Aeq%3Aproduction&f=service%3Aeq%3Acheckout",
  );

  await dialog.getByRole("button", { name: "Pin item" }).click();
  await expect(dialog.getByText("Pinned", { exact: true })).toBeVisible();
  await expect(page.getByTestId("drawer-action")).toHaveText("pin:itm_01JDA0V7Q2");

  await dialog.getByRole("button", { name: "Ask about this" }).click();
  await expect(page.getByTestId("drawer-action")).toHaveText("ask:itm_01JDA0V7Q2");
});

test("timeseries annotation adapter deduplicates deploys, hides test incidents, toggles sources, and caps at 50", async ({
  page,
}) => {
  await page.emulateMedia({ colorScheme: "light" });
  await page.goto(URL);

  const chart = page.getByRole("img", { name: "Revenue per hour" });
  await expect(chart.locator("svg")).toBeVisible();

  const annotationBar = page.getByRole("region", { name: "Timeseries annotations" });
  await expect(annotationBar).toContainText("3 annotations drawn · 1 duplicate deploy merged");
  await expect(annotationBar).toContainText("v2.14.0 (checkout)");
  await expect(annotationBar).toContainText("Checkout error rate > 2% (critical)");
  await expect(annotationBar).toContainText("Parser v4: Extract amount_usd as Decimal");
  await expect(annotationBar).not.toContainText("Hidden test incident");

  // Click commit and parser diff links
  await annotationBar.getByRole("link", { name: "Commit" }).click();
  await expect(page.getByTestId("annotation-link-clicked")).toContainText(
    "https://github.com/acme/storefront/commit/9f8e7d6c",
  );
  await annotationBar.getByRole("link", { name: "Diff" }).click();
  await expect(page.getByTestId("annotation-link-clicked")).toContainText(
    "/acme/storefront/registry/templates/tpl_01JD8Q2M4K?diff=3..4",
  );

  // Toggle deploys source off
  const controls = page.getByRole("region", { name: "Annotation overlay controls" });
  await controls.getByLabel("Deploys").uncheck();
  await expect(annotationBar).toContainText("2 annotations drawn");
  await expect(annotationBar).not.toContainText("v2.14.0 (checkout)");
  await controls.getByLabel("Deploys").check();

  // Enable dense (>50) annotations fixture to verify 50-item cap and collapsed overflow pill
  await controls.getByLabel("Dense annotations (>50 cap)").check();
  await expect(annotationBar).toContainText("50 annotations drawn");
  await expect(annotationBar.locator("li")).toHaveCount(50);
  await expect(annotationBar.getByRole("status")).toContainText("+13 more annotations collapsed");
});

for (const colorScheme of ["light", "dark"] as const) {
  test(`inspect story and open drawer pass axe accessibility checks in ${colorScheme}`, async ({
    page,
  }) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(URL);
    await expect(page.getByRole("img", { name: "Revenue per hour" }).locator("svg")).toBeVisible();
    await expectNoAxeViolations(page);

    await page.getByRole("button", { name: "Inspect Revenue per hour", exact: true }).click();
    await expect(page.getByRole("dialog", { name: "Inspect: Revenue per hour" })).toBeVisible();
    await expectNoAxeViolations(page);
  });
}
