import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";

const BUILDER_URL = "/fixture/primitives/builder/index.html";

async function expectNoAxeViolations(page: Page) {
  const { violations } = await new AxeBuilder({ page })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"])
    .analyze();
  expect(
    violations.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`),
  ).toEqual([]);
}

async function readPersistedSnapshot(page: Page): Promise<{
  spec_version: number;
  pages: Array<{
    id: string;
    title: string;
    ownership: { origin: string; pinned: boolean };
    sections: Array<{ id: string; title: string; items: string[] }>;
  }>;
  items: Array<{
    id: string;
    primitive: string;
    title: string;
    layout: Record<string, unknown>;
    ownership: { origin: string; pinned: boolean; user_modified: string[] };
  }>;
}> {
  const raw = await page.locator('[data-persisted-snapshot="true"]').textContent();
  expect(raw, "persisted snapshot inspector should contain JSON").toBeTruthy();
  return JSON.parse(raw!);
}

function assertStrictTwelveColumnLayout(
  items: ReadonlyArray<{ id: string; layout: Record<string, unknown> }>,
) {
  for (const item of items) {
    const keys = Object.keys(item.layout).sort();
    expect(keys, `item ${item.id} layout must contain only { w, h }`).toEqual(["h", "w"]);
    expect(Number.isInteger(item.layout.w)).toBe(true);
    expect(Number.isInteger(item.layout.h)).toBe(true);
    expect(item.layout.w as number).toBeGreaterThanOrEqual(1);
    expect(item.layout.w as number).toBeLessThanOrEqual(12);
    expect(item.layout.h as number).toBeGreaterThanOrEqual(1);
    expect(item.layout.h as number).toBeLessThanOrEqual(24);
  }
}

function trackPageErrors(page: Page): {
  consoleErrors: string[];
  pageErrors: string[];
  cspViolations: string[];
} {
  const consoleErrors: string[] = [];
  const pageErrors: string[] = [];
  const cspViolations: string[] = [];

  page.on("console", (msg) => {
    if (msg.type() === "error") consoleErrors.push(msg.text());
  });
  page.on("pageerror", (err) => {
    pageErrors.push(err.message);
  });
  void page.addInitScript(() => {
    (window as unknown as { __cspViolations?: string[] }).__cspViolations = [];
    document.addEventListener("securitypolicyviolation", (event) => {
      (window as unknown as { __cspViolations?: string[] }).__cspViolations?.push(
        `${event.violatedDirective}: ${event.blockedURI}`,
      );
    });
  });

  return { consoleErrors, pageErrors, cspViolations };
}

test("builds a dashboard page by hand with sections, items, pin, GridStack drag/resize, view controls, and strict 12-column spec", async ({
  page,
}) => {
  const errors = trackPageErrors(page);
  await page.setViewportSize({ width: 1440, height: 960 });
  await page.emulateMedia({ colorScheme: "light" });
  await page.goto(`${BUILDER_URL}?scenario=empty`);

  // Starts empty and lets the user create the first page by hand.
  await expect(page.getByRole("heading", { name: "This dashboard starts with zero pages" })).toBeVisible();
  await page.getByRole("button", { name: "Create first page" }).click();

  const pageDialog = page.getByRole("dialog", { name: "Create page" });
  await expect(pageDialog).toBeVisible();
  await pageDialog.getByLabel("Page title").fill("Checkout Health");
  await pageDialog.getByLabel("Icon").selectOption("activity");
  await pageDialog.getByLabel("First section title").fill("KPIs");
  await pageDialog.getByLabel(/Pin this page/).check();
  await pageDialog.getByLabel("Order paid: Plan").check();
  await pageDialog.getByRole("button", { name: "Create page" }).click();

  await expect(pageDialog).toHaveCount(0);
  await expect(page.locator('[data-builder-mode="edit"]')).toBeVisible();
  await expect(page.getByRole("tab", { name: /Checkout Health/ })).toHaveAttribute("aria-selected", "true");
  await expect(page.locator("[data-page-pinned]")).toBeVisible();

  // Add a metric_tile item to KPIs.
  const kpiSection = page.getByRole("region", { name: "KPIs" });
  await kpiSection.getByRole("button", { name: "Add item", exact: true }).click();

  let itemDialog = page.getByRole("dialog", { name: "Add item to KPIs" });
  await expect(itemDialog).toBeVisible();
  await itemDialog.getByLabel("Item title").fill("Paid orders");
  await itemDialog.getByLabel("Primitive").selectOption("metric_tile");
  await itemDialog.getByLabel("Source").selectOption("evt_01JD8Q2KZZ");
  await itemDialog.getByLabel("Aggregation").selectOption("sum");
  await itemDialog.getByLabel(/Field/).selectOption("fld_01JD8Q2M9B");
  await itemDialog.getByLabel("Number format").selectOption("currency_usd");
  await itemDialog.getByLabel("Width (1–12 columns)").fill("4");
  await itemDialog.getByLabel("Height (1–24 rows)").fill("2");
  await itemDialog.getByRole("button", { name: "Add item" }).click();
  await expect(itemDialog).toHaveCount(0);

  // Add a timeseries item to KPIs.
  await kpiSection.getByRole("button", { name: "Add item", exact: true }).click();
  itemDialog = page.getByRole("dialog", { name: "Add item to KPIs" });
  await itemDialog.getByLabel("Item title").fill("Revenue trend");
  await itemDialog.getByLabel("Primitive").selectOption("timeseries");
  await itemDialog.getByLabel("Source").selectOption("evt_01JD8Q2KZZ");
  await itemDialog.getByLabel("Aggregation").selectOption("sum");
  await itemDialog.getByLabel(/Field/).selectOption("fld_01JD8Q2M9B");
  await itemDialog.getByLabel("Width (1–12 columns)").fill("8");
  await itemDialog.getByLabel("Height (1–24 rows)").fill("4");
  await itemDialog.getByRole("button", { name: "Add item" }).click();
  await expect(itemDialog).toHaveCount(0);

  // Add a second section.
  await page.getByRole("button", { name: "Add section" }).click();
  await page.getByLabel("New section title").fill("Breakdown & Notes");
  await page.getByRole("button", { name: "Add section", exact: true }).click();

  const secondSection = page.getByRole("region", { name: "Breakdown & Notes" });
  await expect(secondSection).toBeVisible();

  // Add a pinned bar item in the second section.
  await secondSection.getByRole("button", { name: "Add item", exact: true }).click();
  itemDialog = page.getByRole("dialog", { name: "Add item to Breakdown & Notes" });
  await itemDialog.getByLabel("Item title").fill("Revenue by plan");
  await itemDialog.getByLabel("Primitive").selectOption("bar");
  await itemDialog.getByLabel("Source").selectOption("evt_01JD8Q2KZZ");
  await itemDialog.getByLabel("Aggregation").selectOption("sum");
  await itemDialog.getByLabel(/Field/).selectOption("fld_01JD8Q2M9B");
  await itemDialog.getByLabel(/Group by dimension/).selectOption("fld_01JD8Q2M9F");
  await itemDialog.getByLabel("Width (1–12 columns)").fill("6");
  await itemDialog.getByLabel("Height (1–24 rows)").fill("4");
  await itemDialog.getByLabel(/Pin this item/).check();
  await itemDialog.getByRole("button", { name: "Add item" }).click();
  await expect(itemDialog).toHaveCount(0);

  // Add a note item and verify literal-number validation blocks saving until fixed.
  await secondSection.getByRole("button", { name: "Add item", exact: true }).click();
  itemDialog = page.getByRole("dialog", { name: "Add item to Breakdown & Notes" });
  await itemDialog.getByLabel("Item title").fill("Checkout note");
  await itemDialog.getByLabel("Primitive").selectOption("note");
  await itemDialog.getByLabel(/Note text/).fill("Observed 42 paid orders this hour.");
  await itemDialog.getByRole("button", { name: "Add item" }).click();
  await expect(itemDialog.getByText("Fix item configuration before saving")).toBeVisible();
  await expect(itemDialog.locator("li").filter({ hasText: /literal numbers/i })).toBeVisible();

  await itemDialog.getByLabel(/Note text/).fill("Observed {{total}} paid orders in window.");
  await itemDialog.getByRole("button", { name: "Add item" }).click();
  await expect(itemDialog).toHaveCount(0);

  // Edit the first item: rename and pin it.
  await kpiSection.getByRole("button", { name: "Edit Paid orders" }).click();
  itemDialog = page.getByRole("dialog", { name: "Edit item" });
  await itemDialog.getByLabel("Item title").fill("Paid revenue");
  await itemDialog.getByLabel(/Pin this item/).check();
  await itemDialog.getByRole("button", { name: "Update item" }).click();
  await expect(itemDialog).toHaveCount(0);

  // Verify real GridStack is mounted in Edit mode inside KPIs.
  const kpiGrid = kpiSection.locator(".grid-stack");
  await expect(kpiGrid).toBeVisible();
  await expect(kpiGrid.locator(".grid-stack-item")).toHaveCount(2);

  // Resize "Paid revenue" via GridStack's pointer resize handle (widen from 4 cols to >= 5 cols).
  const firstWidget = kpiGrid.locator(".grid-stack-item").first();
  const resizeHandle = firstWidget.locator(".ui-resizable-e, .ui-resizable-se").first();
  await expect(resizeHandle).toBeVisible();
  const handleBox = await resizeHandle.boundingBox();
  expect(handleBox).not.toBeNull();
  await page.mouse.move(handleBox!.x + handleBox!.width / 2, handleBox!.y + handleBox!.height / 2);
  await page.mouse.down();
  await page.mouse.move(handleBox!.x + 240, handleBox!.y + handleBox!.height / 2, { steps: 10 });
  await page.mouse.up();

  await expect
    .poll(async () => {
      const badge = await firstWidget.locator("[data-item-layout]").textContent();
      const width = Number((badge ?? "").split("×")[0]);
      return width;
    })
    .toBeGreaterThanOrEqual(5);

  // Drag "Paid revenue" past "Revenue trend" via GridStack's drag handle to reorder.
  const dragHandle = firstWidget.locator('[data-drag-handle="true"]');
  const secondWidget = kpiGrid.locator(".grid-stack-item").nth(1);
  const srcBox = await dragHandle.boundingBox();
  const dstBox = await secondWidget.boundingBox();
  expect(srcBox).not.toBeNull();
  expect(dstBox).not.toBeNull();

  await page.mouse.move(srcBox!.x + srcBox!.width / 2, srcBox!.y + srcBox!.height / 2);
  await page.mouse.down();
  await page.mouse.move(dstBox!.x + dstBox!.width * 0.75, dstBox!.y + dstBox!.height * 0.75, {
    steps: 12,
  });
  await page.mouse.up();

  // Save revision 1 and inspect the persisted 12-column JSON spec.
  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.locator('[data-save-status="saved"]')).toContainText("Saved revision 1.");
  await expect(page.locator('[data-revision-badge="true"]')).toHaveText("Rev 1");

  const persisted = await readPersistedSnapshot(page);
  expect(persisted.spec_version).toBe(1);
  expect(persisted.pages).toHaveLength(1);
  expect(persisted.pages[0]!.title).toBe("Checkout Health");
  expect(persisted.pages[0]!.ownership.pinned).toBe(true);
  expect(persisted.pages[0]!.sections).toHaveLength(2);
  expect(persisted.items).toHaveLength(4);
  assertStrictTwelveColumnLayout(persisted.items);

  const paidRevenueItem = persisted.items.find((i) => i.title === "Paid revenue");
  expect(paidRevenueItem).toBeDefined();
  expect(paidRevenueItem!.ownership.pinned).toBe(true);
  expect(paidRevenueItem!.layout.w as number).toBeGreaterThanOrEqual(5);

  // Exit edit mode -> pure CSS Grid view mode (GridStack unmounted, no pixel inline styles).
  await page.getByRole("button", { name: "Done editing" }).click();
  await expect(page.locator('[data-builder-mode="view"]')).toBeVisible();
  await expect(page.locator(".grid-stack")).toHaveCount(0);

  const viewCells = page.locator("[data-col-span][data-row-span]");
  await expect(viewCells).toHaveCount(4);
  for (let i = 0; i < 4; i++) {
    const cell = viewCells.nth(i);
    await expect(cell).toBeVisible();
    const inlineStyle = await cell.getAttribute("style");
    expect(inlineStyle ?? "").toBe("");
    const box = await cell.boundingBox();
    expect(box).not.toBeNull();
    expect(box!.width).toBeGreaterThan(150);
    expect(box!.height).toBeGreaterThan(60);
  }

  // Page filter bar updates live rendered primitive values.
  const paidCard = page.locator('[data-item-id]').filter({ hasText: "Paid revenue" }).first();
  const beforeValue = await paidCard.textContent();
  await page.getByLabel("Time range").selectOption("7d");
  await expect
    .poll(async () => paidCard.textContent())
    .not.toBe(beforeValue);

  // Inspect drawer opens from a built item and shows IR, SQL, and 10 sample rows.
  await page.getByRole("button", { name: "Inspect Paid revenue", exact: true }).click();
  const inspectDialog = page.getByRole("dialog", { name: "Inspect: Paid revenue" });
  await expect(inspectDialog).toBeVisible();
  await expect(inspectDialog.locator("pre code").filter({ hasText: "SELECT" }).first()).toBeVisible();
  await expect(
    inspectDialog.getByRole("region", { name: "Sample rows table" }).locator("tbody tr"),
  ).toHaveCount(10);
  await page.keyboard.press("Escape");
  await expect(inspectDialog).toHaveCount(0);

  const csp = await page.evaluate(
    () => (window as unknown as { __cspViolations?: string[] }).__cspViolations ?? [],
  );
  expect(csp).toEqual([]);
  expect(errors.pageErrors).toEqual([]);
  expect(errors.consoleErrors).toEqual([]);
});

test("supports keyboard-only editing, GridStack keyboard reorder/resize, and passes axe-core WCAG 2.2 AA in light and dark modes", async ({
  page,
}) => {
  const errors = trackPageErrors(page);
  await page.setViewportSize({ width: 1440, height: 960 });
  await page.emulateMedia({ colorScheme: "light" });
  await page.goto(`${BUILDER_URL}?scenario=seeded`);

  await expect(page.locator('[data-revision-badge="true"]')).toHaveText("Rev 3");
  await expectNoAxeViolations(page);

  // Enter edit mode via keyboard.
  const editToggle = page.getByRole("button", { name: "Edit dashboard" });
  await editToggle.focus();
  await page.keyboard.press("Enter");
  await expect(page.locator('[data-builder-mode="edit"]')).toBeVisible();
  await expectNoAxeViolations(page);

  // Focus the keyboard-accessible drag/resize handle on Paid revenue.
  const handle = page.getByRole("button", { name: /Move or resize Paid revenue/ });
  await handle.focus();
  await expect(handle).toBeFocused();

  const layoutBadge = page.locator('[data-item-layout="itm_01JDA0V7Q1"]');
  await expect(layoutBadge).toHaveText("4×2");

  // Shift+ArrowRight widens width by 1 column.
  await page.keyboard.press("Shift+ArrowRight");
  await expect(layoutBadge).toHaveText("5×2");
  await expect(page.locator('[data-builder-announcer="true"]')).toContainText(
    "Resized Paid revenue to 5 columns wide by 2 rows tall.",
  );

  // Shift+ArrowDown increases height by 1 row.
  await page.keyboard.press("Shift+ArrowDown");
  await expect(layoutBadge).toHaveText("5×3");

  // ArrowRight reorders Paid revenue after Revenue over time inside its section.
  await page.keyboard.press("ArrowRight");
  await expect(page.locator('[data-builder-announcer="true"]')).toContainText(
    "Moved Paid revenue to position 2 of 2.",
  );

  // Toggle pin on Paid revenue with keyboard.
  const pinButton = page.getByRole("button", { name: "Pin Paid revenue", exact: true });
  await pinButton.focus();
  await page.keyboard.press("Enter");
  await expect(page.getByRole("button", { name: "Pin Paid revenue", exact: true })).toHaveAttribute(
    "aria-pressed",
    "true",
  );

  // Save revision with keyboard.
  const saveButton = page.getByRole("button", { name: "Save revision" });
  await saveButton.focus();
  await page.keyboard.press("Enter");
  await expect(page.locator('[data-save-status="saved"]')).toContainText("Saved revision 4.");

  const persisted = await readPersistedSnapshot(page);
  assertStrictTwelveColumnLayout(persisted.items);
  const paid = persisted.items.find((i) => i.id === "itm_01JDA0V7Q1")!;
  expect(paid.layout).toEqual({ w: 5, h: 3 });
  expect(paid.ownership.pinned).toBe(true);
  expect(persisted.pages[0]!.sections[0]!.items[1]).toBe("itm_01JDA0V7Q1");

  // Verify dark mode contrast & accessibility in both Edit and View modes.
  await page.emulateMedia({ colorScheme: "dark", reducedMotion: "reduce" });
  await expectNoAxeViolations(page);

  await page.getByRole("button", { name: "Done editing" }).click();
  await expect(page.locator('[data-builder-mode="view"]')).toBeVisible();
  await expectNoAxeViolations(page);

  const csp = await page.evaluate(
    () => (window as unknown as { __cspViolations?: string[] }).__cspViolations ?? [],
  );
  expect(csp).toEqual([]);
  expect(errors.pageErrors).toEqual([]);
  expect(errors.consoleErrors).toEqual([]);
});

test("handles loading, load error retry, transient save failure, server validation error, and stale-revision conflict recovery", async ({
  page,
}) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.emulateMedia({ colorScheme: "light" });

  // 1. Slow initial load shows aria-busy loading indicator until resolved.
  await page.goto(`${BUILDER_URL}?scenario=slow-load`);
  await expect(page.locator('[aria-busy="true"]')).toContainText("Loading dashboard specification");
  await page.getByRole("button", { name: "Finish initial load" }).click();
  await expect(page.locator('[data-revision-badge="true"]')).toHaveText("Rev 3");

  // 2. Initial load error shows retry notice and recovers.
  await page.goto(`${BUILDER_URL}?scenario=load-error`);
  await expect(page.getByText("Could not load dashboard")).toBeVisible();
  await expect(page.getByText("Fixture simulated initial load failure.")).toBeVisible();
  await page.getByRole("button", { name: "Retry" }).click();
  await expect(page.locator('[data-revision-badge="true"]')).toHaveText("Rev 3");

  // 3. Transient save failure (503) preserves unsaved edits and retries cleanly.
  await page.getByRole("button", { name: "Pin Paid revenue", exact: true }).click();
  await expect(page.locator('[data-dirty-badge="true"]')).toBeVisible();
  await page.locator("#harness-save-mode").selectOption("server_error");
  await page.getByRole("button", { name: "Save revision" }).click();

  await expect(page.getByText("Could not save dashboard")).toBeVisible();
  await expect(page.getByText("Transient 503 error while writing dashboard revision.", { exact: true })).toBeVisible();
  await expect(page.locator('[data-dirty-badge="true"]')).toBeVisible();

  await page.getByRole("button", { name: "Retry save" }).click();
  await expect(page.locator('[data-save-status="saved"]')).toContainText("Saved revision 4.");
  await expect(page.locator('[data-revision-badge="true"]')).toHaveText("Rev 4");

  // 4. Server validation error lists retired-field issue.
  await page.getByRole("button", { name: "Pin Paid revenue", exact: true }).click();
  await page.locator("#harness-save-mode").selectOption("validation_error");
  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.getByText("Server validation rejected the dashboard spec.")).toBeVisible();
  await expect(page.getByText(/legacy_sku.*fld_01RETIRED01/)).toBeVisible();

  // 5. Stale revision conflict: overwrite over latest server revision (4 -> 5 -> 6).
  await page.getByRole("button", { name: "Simulate concurrent edit" }).click();
  await expect(page.locator('[data-server-rev="5"]')).toBeVisible();
  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.getByText("Revision conflict (server is at revision 5)")).toBeVisible();

  await page.getByRole("button", { name: "Save my changes over Rev 5" }).click();
  await expect(page.locator('[data-save-status="saved"]')).toContainText("Saved revision 6.");
  await expect(page.locator('[data-revision-badge="true"]')).toHaveText("Rev 6");

  // 6. Stale revision conflict: reload latest server revision (6 -> 7).
  await page.getByRole("button", { name: "Pin page Revenue", exact: true }).click();
  await page.getByRole("button", { name: "Simulate concurrent edit" }).click();
  await expect(page.locator('[data-server-rev="7"]')).toBeVisible();
  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.getByText("Revision conflict (server is at revision 7)")).toBeVisible();

  await page.getByRole("button", { name: "Reload latest (Rev 7)" }).click();
  await expect(page.locator('[data-revision-badge="true"]')).toHaveText("Rev 7");
  await expect(page.locator('[data-dirty-badge="true"]')).toHaveCount(0);
  await expect(page.getByRole("heading", { name: "Remote update v7" })).toBeVisible();
});

test("can create and render all remaining closed display primitives through ItemForm and save valid 12-column specs", async ({
  page,
}) => {
  const errors = trackPageErrors(page);
  await page.setViewportSize({ width: 1440, height: 960 });
  await page.emulateMedia({ colorScheme: "light" });
  await page.goto(`${BUILDER_URL}?scenario=seeded`);

  await page.getByRole("button", { name: "Edit dashboard" }).click();
  const overview = page.locator('section[data-section-id="sec_overview"]');

  const remainingPrimitives = [
    { primitive: "funnel", title: "Checkout funnel" },
    { primitive: "retention", title: "Buyer retention" },
    { primitive: "distribution", title: "Order amount distribution" },
    { primitive: "heatmap", title: "Traffic heatmap" },
    { primitive: "table", title: "Plan breakdown table" },
    { primitive: "log_stream", title: "Checkout log stream" },
    { primitive: "entity_list", title: "Top accounts" },
    { primitive: "entity_timeline", title: "Account activity" },
  ] as const;

  for (const entry of remainingPrimitives) {
    await overview.getByRole("button", { name: "Add item", exact: true }).click();
    const dlg = page.getByRole("dialog", { name: "Add item to Overview" });
    await dlg.getByLabel("Item title").fill(entry.title);
    await dlg.getByLabel("Primitive").selectOption(entry.primitive);
    await dlg.getByRole("button", { name: "Add item" }).click();
    await expect(dlg).toHaveCount(0);
  }

  await page.getByRole("button", { name: "Save revision" }).click();
  await expect(page.locator('[data-save-status="saved"]')).toContainText("Saved revision 4.");

  const persisted = await readPersistedSnapshot(page);
  const primitiveSet = new Set(persisted.items.map((item) => item.primitive));
  expect(primitiveSet.size).toBe(13);
  assertStrictTwelveColumnLayout(persisted.items);

  await page.getByRole("button", { name: "Done editing" }).click();
  for (const entry of remainingPrimitives) {
    await expect(page.locator(`[data-item-primitive="${entry.primitive}"]`).first()).toBeVisible();
  }

  expect(errors.pageErrors).toEqual([]);
  expect(errors.consoleErrors).toEqual([]);
});
