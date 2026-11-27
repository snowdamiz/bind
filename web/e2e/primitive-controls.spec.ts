import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";

const QUERY_REQUEST_IDS = [
  "itm_01JDA0V7Q1",
  "itm_01JDA0V7Q2",
  "itm_01JDA0V7Q3",
  "itm_01JDA0V7Q4",
  "itm_01JDA0V7Q5:orders_total",
] as const;

async function waitForAllReady(page: Page) {
  for (const id of QUERY_REQUEST_IDS) {
    await expect(page.locator(`[data-request-id="${id}"]`)).toHaveAttribute("data-status", "ready");
  }
}

async function readRunCounts(page: Page): Promise<Record<string, number>> {
  const counts: Record<string, number> = {};
  for (const id of QUERY_REQUEST_IDS) {
    const raw = await page.locator(`[data-request-id="${id}"]`).getAttribute("data-run-count");
    counts[id] = Number(raw ?? "0");
  }
  return counts;
}

async function readEffectiveQuery(page: Page, requestId: string): Promise<Record<string, unknown>> {
  const text = await page.locator(`[data-effective-query="${requestId}"]`).textContent();
  return JSON.parse(text ?? "{}") as Record<string, unknown>;
}

async function expectNoViolations(page: Page) {
  const { violations } = await new AxeBuilder({ page })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"])
    .analyze();
  expect(
    violations.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`),
  ).toEqual([]);
}

test.describe("dashboard control primitives", () => {
  test("changing time range refreshes every query-backed item and leaves alert_list untouched", async ({ page }) => {
    await page.goto("/fixture/primitives/controls/index.html");
    await waitForAllReady(page);

    // Reset button is hidden while state matches defaults.
    await expect(page.getByRole("button", { name: "Reset filters" })).toHaveCount(0);

    // Non-query-backed alert_list renders statically and never issues a query request.
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q6"]')).toHaveCount(0);
    await expect(page.getByRole("region", { name: "Open alerts" }).getByRole("listitem")).toHaveCount(2);

    // Initial 24h + env=production baseline.
    const initialCounts = await readRunCounts(page);
    for (const id of QUERY_REQUEST_IDS) {
      expect(initialCounts[id]).toBe(1);
    }

    const tile = page.getByRole("article", { name: "Paid revenue", exact: true });
    const note = page.getByRole("article", { name: "Dashboard note" });
    const logs = page.getByRole("region", { name: "Error logs" });
    await expect(tile).toContainText("$9,700.00");
    await expect(note).toContainText("Observed paid orders in window: 8.");
    await expect(logs).toContainText("3 lines shown");

    // 1. Switch relative time range from 24h -> 7d: every query-backed item must refresh.
    await page.getByLabel("Time range").selectOption("7d");
    for (const id of QUERY_REQUEST_IDS) {
      await expect(page.locator(`[data-request-id="${id}"]`)).toHaveAttribute("data-run-count", "2");
    }
    await waitForAllReady(page);

    await expect(tile).toContainText("$21,750.00");
    await expect(note).toContainText("Observed paid orders in window: 12.");
    await expect(logs).toContainText("4 lines shown");

    for (const id of QUERY_REQUEST_IDS) {
      const query = await readEffectiveQuery(page, id);
      expect(query.time).toEqual({ range: "7d" });
    }

    // 2. Switch relative time range from 7d -> 15m: every query-backed item refreshes again.
    await page.getByLabel("Time range").selectOption("15m");
    for (const id of QUERY_REQUEST_IDS) {
      await expect(page.locator(`[data-request-id="${id}"]`)).toHaveAttribute("data-run-count", "3");
    }
    await waitForAllReady(page);

    await expect(tile).toContainText("$1,600.00");
    await expect(note).toContainText("Observed paid orders in window: 2.");
    await expect(logs).toContainText("1 line shown");

    // 3. Reversed custom range is rejected with an alert and does NOT trigger queries.
    await page.getByLabel("Time range").selectOption("custom");
    const customForm = page.getByRole("form", { name: "Custom time range" });
    await expect(customForm).toBeVisible();
    await customForm.getByLabel("Custom range start").fill("2026-11-26T18:00:00");
    await customForm.getByLabel("Custom range end").fill("2026-11-26T10:00:00");
    await customForm.getByRole("button", { name: "Apply" }).click();
    await expect(customForm.getByRole("alert")).toContainText("earlier than end time");
    for (const id of QUERY_REQUEST_IDS) {
      await expect(page.locator(`[data-request-id="${id}"]`)).toHaveAttribute("data-run-count", "3");
    }

    // 4. Valid custom absolute range: every query-backed item refreshes with RFC 3339 [from, until).
    await customForm.getByLabel("Custom range start").fill("2026-11-26T10:00:00");
    await customForm.getByLabel("Custom range end").fill("2026-11-26T18:00:00");
    await customForm.getByRole("button", { name: "Apply" }).click();

    for (const id of QUERY_REQUEST_IDS) {
      await expect(page.locator(`[data-request-id="${id}"]`)).toHaveAttribute("data-run-count", "4");
    }
    await waitForAllReady(page);

    for (const id of QUERY_REQUEST_IDS) {
      const query = await readEffectiveQuery(page, id);
      const time = query.time as { from?: string; until?: string };
      expect(typeof time.from).toBe("string");
      expect(typeof time.until).toBe("string");
      expect(Date.parse(time.from!)).toBeLessThan(Date.parse(time.until!));
    }
  });

  test("comparison, scope filter, field filter, group switches, empty states, and reset deterministically update effective requests", async ({
    page,
  }) => {
    await page.goto("/fixture/primitives/controls/index.html");
    await waitForAllReady(page);

    const tile = page.getByRole("article", { name: "Paid revenue", exact: true });
    const barSection = page.getByRole("region", { name: "Revenue breakdown" });
    const tableSection = page.getByRole("region", { name: "Order summary" });
    const logsSection = page.getByRole("region", { name: "Error logs" });

    // 1. Toggle comparison: updates comparison-capable items only; log_stream is NOT re-queried and has no compare key.
    const compareBtn = page.getByRole("button", { name: "Compare previous period" });
    await compareBtn.click();
    await expect(compareBtn).toHaveAttribute("aria-pressed", "true");
    await expect(page.getByRole("button", { name: "Reset filters" })).toBeVisible();
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q1"]')).toHaveAttribute("data-run-count", "2");
    await waitForAllReady(page);

    await expect(tile).toContainText("vs. previous period");
    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q1")).time).toEqual({
      range: "24h",
      compare: "previous_period",
    });
    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q4")).time).toEqual({ range: "24h" });
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q4"]')).toHaveAttribute("data-run-count", "1");

    // 2. Scope filter: select service = checkout, then add billing -> becomes `in: ["billing", "checkout"]`.
    await page.locator('[data-scope-field="service"] button').click();
    const servicePanel = page.getByRole("group", { name: "Filter by Service" });
    await servicePanel.getByLabel("checkout").check();
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q4"]')).toHaveAttribute("data-run-count", "2");
    await waitForAllReady(page);

    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q4")).filters).toEqual([
      { field: "severity", op: "gte", value: 17 },
      { field: "env", op: "eq", value: "production" },
      { field: "service", op: "eq", value: "checkout" },
    ]);
    await expect(logsSection).toContainText("1 line shown");

    await servicePanel.getByLabel("billing").check();
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q4"]')).toHaveAttribute("data-run-count", "3");
    await waitForAllReady(page);

    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q1")).filters).toEqual([
      { field: "env", op: "eq", value: "production" },
      { field: "service", op: "in", value: ["billing", "checkout"] },
    ]);
    await page.keyboard.press("Escape");

    // 3. Field filter (fld_01JD8Q2M9F Plan) using observed suggestion "enterprise":
    //    applies to event-backed items, NEVER leaks into project-scoped log_stream.
    const logsCountBeforeField = await page
      .locator('[data-request-id="itm_01JDA0V7Q4"]')
      .getAttribute("data-run-count");

    await page.locator('[data-field-id="fld_01JD8Q2M9F"] button').click();
    const planPanel = page.getByRole("group", { name: "Filter by Plan" });
    await planPanel.getByRole("button", { name: "enterprise" }).click();
    await waitForAllReady(page);

    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q1")).filters).toEqual([
      { field: "env", op: "eq", value: "production" },
      { field: "service", op: "in", value: ["billing", "checkout"] },
      { field: "fld_01JD8Q2M9F", op: "eq", value: "enterprise" },
    ]);
    await expect(tile).toContainText("$7,700.00");
    // LogStream must not have received fld_01JD8Q2M9F nor re-executed.
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q4"]')).toHaveAttribute(
      "data-run-count",
      logsCountBeforeField!,
    );
    expect(JSON.stringify((await readEffectiveQuery(page, "itm_01JDA0V7Q4")).filters)).not.toContain(
      "fld_01JD8Q2M9F",
    );

    // 4. FilterBar group_switch ("Bar breakdown"): changes ONLY Bar item group_by.
    const countsBeforeBarGroup = await readRunCounts(page);
    await page.getByLabel("Bar breakdown").selectOption("service");
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q2"]')).toHaveAttribute(
      "data-run-count",
      String(countsBeforeBarGroup["itm_01JDA0V7Q2"]! + 1),
    );
    await waitForAllReady(page);

    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q2")).group_by).toEqual(["service"]);
    await expect(barSection.getByRole("img", { name: "Revenue breakdown" })).toHaveAccessibleDescription(
      /checkout.*billing/,
    );
    expect(await readRunCounts(page)).toEqual({
      ...countsBeforeBarGroup,
      itm_01JDA0V7Q2: countsBeforeBarGroup["itm_01JDA0V7Q2"]! + 1,
    });

    // 5. Item-level segmented group_switch ("Table rows by"): changes ONLY Table item group_by.
    const countsBeforeTableGroup = await readRunCounts(page);
    await page.getByRole("group", { name: "Table rows by" }).getByRole("button", { name: "Release" }).click();
    await expect(page.locator('[data-request-id="itm_01JDA0V7Q3"]')).toHaveAttribute(
      "data-run-count",
      String(countsBeforeTableGroup["itm_01JDA0V7Q3"]! + 1),
    );
    await waitForAllReady(page);

    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q3")).group_by).toEqual(["release"]);
    await expect(tableSection.getByRole("columnheader", { name: /Release/ })).toBeVisible();
    expect(await readRunCounts(page)).toEqual({
      ...countsBeforeTableGroup,
      itm_01JDA0V7Q3: countsBeforeTableGroup["itm_01JDA0V7Q3"]! + 1,
    });

    // 6. Empty state explanation: select staging env + enterprise plan (0 matching records) -> cites active filter.
    await page.locator('[data-scope-field="env"] button').click();
    const envPanel = page.getByRole("group", { name: "Filter by Environment" });
    await envPanel.getByLabel("production").uncheck();
    await envPanel.getByLabel("staging").check();
    await page.keyboard.press("Escape");
    await waitForAllReady(page);
    await expect(tile).toContainText("No matching data for env = staging");
    await expect(barSection).toContainText("No matching data");
    await expect(barSection).toContainText("Plan = enterprise");

    // 7. Removing an active chip clears that filter immediately.
    await page.getByRole("button", { name: "Remove filter: Plan = enterprise" }).click();
    await waitForAllReady(page);
    await expect(tile).toContainText("$100.00");

    // 8. Reset filters restores all defaults cleanly and hides Reset button.
    await page.getByRole("button", { name: "Reset filters" }).click();
    await waitForAllReady(page);
    await expect(page.getByRole("button", { name: "Reset filters" })).toHaveCount(0);
    await expect(compareBtn).toHaveAttribute("aria-pressed", "false");
    await expect(tile).toContainText("$9,700.00");
    await expect(tableSection.getByRole("columnheader", { name: /Service/ })).toBeVisible();
    expect((await readEffectiveQuery(page, "itm_01JDA0V7Q2")).group_by).toEqual(["fld_01JD8Q2M9F"]);
  });

  for (const colorScheme of ["light", "dark"] as const) {
    test(`controls fixture passes axe-core in ${colorScheme} mode`, async ({ page }) => {
      await page.emulateMedia({ colorScheme });
      await page.goto("/fixture/primitives/controls/index.html");
      await waitForAllReady(page);
      await expectNoViolations(page);

      // Open Scope popover and check accessibility in open state too.
      await page.locator('[data-scope-field="service"] button').click();
      await expect(page.getByRole("group", { name: "Filter by Service" })).toBeVisible();
      await expectNoViolations(page);
      await page.keyboard.press("Escape");

      // Open Field filter popover and check accessibility in open state too.
      await page.locator('[data-field-id="fld_01JD8Q2M9F"] button').click();
      await expect(page.getByRole("group", { name: "Filter by Plan" })).toBeVisible();
      await expectNoViolations(page);
    });
  }
});
