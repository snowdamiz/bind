import { expect, test, type Locator, type Page } from "@playwright/test";
import { ORDER_PAID_SAMPLE, REGISTRY_NOW } from "../fixture/registry.ts";
import { signInWithGitHub } from "./helpers.ts";

const SCREENSHOTS = "test-results/screens";

const STOREFRONT_ORDER = [
  "worker {worker_id} heartbeat",
  "{method} {path} {status} in {elapsed}ms",
  "order {order_id} paid {amount} in {elapsed}ms",
  "checkout v1 completed {order_id}",
  '{ "msg": "inventory reserved", "sku": {sku}, "qty": {qty} }',
  "search {query} returned {hits} hits",
  "cart {cart_id} abandoned after {minutes} minutes",
  "refund issued for {order_id}",
  "payment provider {provider} timed out after {elapsed}ms",
];

test.use({ locale: "en-US", timezoneId: "UTC" });

test.beforeEach(async ({ page }) => {
  await page.clock.setFixedTime(new Date(REGISTRY_NOW));
});

function templates(page: Page) {
  return page.getByRole("list", { name: "Templates" });
}

function fact(scope: Locator, term: string): Locator {
  return scope.locator("dl > div").filter({ has: scope.page().locator("dt", { hasText: new RegExp(`^${term}$`) }) }).locator("dd");
}

async function setConditions(page: Page, conditions: { fail_next?: number; delay_ms?: number }) {
  const response = await page.request.post("/__fixture/registry/conditions", { data: conditions });
  expect(response.status(), "the fixture accepted the registry conditions").toBe(200);
}

async function expectNoSideScroll(page: Page) {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  expect(overflow, "the page does not scroll sideways").toBeLessThanOrEqual(0);
}

test.describe("the registry templates page", () => {
  test("opens a template and sees its counts, first and last seen, and samples", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/registry");
    await expect(page.getByRole("heading", { name: "Registry", level: 1 })).toBeVisible();
    await expect(page).toHaveTitle("Registry · Storefront · Bind");
    await expect(page.getByRole("navigation", { name: "Project" }).getByRole("link", { name: "Registry" })).toHaveAttribute("data-active");

    await expect(templates(page).getByRole("listitem")).toHaveCount(STOREFRONT_ORDER.length);
    expect(await templates(page).getByRole("link").allTextContents()).toEqual(STOREFRONT_ORDER);
    await expect(page.getByText("9 templates, 9,007,199,256,014,425 records")).toBeVisible();

    const heartbeat = templates(page).getByRole("listitem").first();
    await expect(fact(heartbeat, "Records")).toHaveText("9,007,199,254,740,993");
    expect(await fact(heartbeat, "Records").evaluate((element) => element.scrollWidth <= element.clientWidth)).toBe(true);

    const row = templates(page).getByRole("listitem").filter({ has: page.getByRole("link", { name: "order {order_id} paid {amount} in {elapsed}ms" }) });
    await expect(row).toContainText("order.paid");
    await expect(row).toContainText("src/checkout/pay.ts:88");
    await expect(fact(row, "Status")).toHaveText("Active");
    await expect(fact(row, "Records")).toHaveText("48,210");
    await expect(fact(row, "Last seen")).toHaveText("1 minute ago");
    await expect(fact(row, "First seen")).toHaveText("6 days ago");
    await expect(fact(row, "First seen").locator("time")).toHaveAttribute("datetime", "2026-11-20T09:14:03.120Z");

    await row.getByRole("link").click();
    await expect(page).toHaveURL("/acme/storefront/registry/templates/tpl_fxOrderPaid");
    await expect(page).toHaveTitle("tpl_fxOrderPaid · Registry · Storefront · Bind");
    await expect(page.getByRole("navigation", { name: "Project" }).getByRole("link", { name: "Registry" })).toHaveAttribute("data-active");
    const heading = page.getByRole("heading", { level: 1 });
    await expect(heading).toHaveText("order {order_id} paid {amount} in {elapsed}ms");
    await expect(heading).toBeFocused();

    const article = page.getByRole("article");
    await expect(article).toContainText("order.paid");
    await expect(article).toContainText("tpl_fxOrderPaid");
    await expect(fact(article, "Records")).toHaveText("48,210");
    await expect(fact(article, "First seen").locator("time")).toHaveAttribute("datetime", "2026-11-20T09:14:03.120Z");
    await expect(fact(article, "First seen").locator("time")).toHaveText(/^Nov 20, 2026(?:,| at) 09:14:03 UTC$/);
    await expect(fact(article, "First seen")).toContainText("6 days ago");
    await expect(fact(article, "Last seen").locator("time")).toHaveAttribute("datetime", "2026-11-26T11:58:12.004Z");
    await expect(fact(article, "Last seen").locator("time")).toHaveText(/^Nov 26, 2026(?:,| at) 11:58:12 UTC$/);
    await expect(fact(article, "Last seen")).toContainText("1 minute ago");
    await expect(fact(article, "Source")).toHaveText("src/checkout/pay.ts:88Text line");

    const samples = page.getByRole("list", { name: "Samples" }).getByRole("listitem");
    await expect(samples).toHaveCount(20);
    await expect(samples.first()).toHaveText(ORDER_PAID_SAMPLE);
    await expect(samples.nth(19)).toHaveText("order ord_8945 paid 7069 in 375ms");

    await page.getByRole("link", { name: "Templates", exact: true }).click();
    await expect(page).toHaveURL("/acme/storefront/registry");
    await expect(templates(page).getByRole("listitem")).toHaveCount(STOREFRONT_ORDER.length);
  });

  test("opens a template and goes back with the keyboard alone", async ({ page, browserName }) => {
    const tab = browserName === "webkit" ? "Alt+Tab" : "Tab";
    await signInWithGitHub(page, "/acme/storefront/registry");
    const link = templates(page).getByRole("link", { name: "search {query} returned {hits} hits" });
    await link.focus();
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL("/acme/storefront/registry/templates/tpl_fxSearchQuery");
    await expect(page.getByRole("heading", { level: 1 })).toBeFocused();
    await expect(page.getByRole("list", { name: "Samples" }).getByRole("listitem")).toHaveCount(6);

    await page.keyboard.press(`Shift+${tab}`);
    await expect(page.getByRole("link", { name: "Templates", exact: true })).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL("/acme/storefront/registry");
    await expect(link).toBeVisible();
  });

  test("explains a template no line has matched, one with no samples kept, and one that does not exist", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/registry/templates/tpl_fxProviderTimeout");
    const article = page.getByRole("article");
    await expect(page.getByRole("heading", { level: 1 })).toHaveText("payment provider {provider} timed out after {elapsed}ms");
    await expect(article).toContainText("Dormant");
    await expect(article).toContainText("No event type yet");
    await expect(article).toContainText("Bind knows this logging call from your code. It has no spec and no event type yet.");
    await expect(fact(article, "Records")).toHaveText("0");
    await expect(fact(article, "First seen")).toHaveText("Never");
    await expect(fact(article, "Last seen")).toHaveText("Never");
    await expect(article.getByText("No line has matched this template yet. Samples appear here once one does.")).toBeVisible();
    await expect(page.getByRole("list", { name: "Samples" })).toHaveCount(0);

    await page.goto("/acme/storefront/registry/templates/tpl_fxRefundIssued");
    await expect(fact(page.getByRole("article"), "Records")).toHaveText("2");
    await expect(page.getByText("Bind counted records for this template but kept no sample lines.")).toBeVisible();

    const missing = page.waitForResponse((r) => r.url().endsWith("/v1/projects/prj_fx_storefront/registry/templates/tpl_fxMissing"));
    await page.goto("/acme/storefront/registry/templates/tpl_fxMissing");
    expect((await missing).status()).toBe(404);
    await expect(page.getByRole("heading", { name: "Template not found", level: 1 })).toBeVisible();
    await expect(page.getByText("Storefront has no template tpl_fxMissing that you can open.", { exact: false })).toBeVisible();

    const asked: string[] = [];
    page.on("request", (request) => {
      if (new URL(request.url()).pathname.startsWith("/v1/projects/") && request.url().includes("/registry/templates/")) asked.push(request.url());
    });
    await page.goto("/acme/storefront/registry/templates/not-a-template");
    await expect(page.getByRole("heading", { name: "Template not found", level: 1 })).toBeVisible();
    expect(asked, "a malformed template ID is never sent to the API").toEqual([]);
    await page.getByRole("link", { name: "Back to templates" }).click();
    await expect(page).toHaveURL("/acme/storefront/registry");
  });

  test("shows an empty project's registry with a way to send the first log", async ({ page }) => {
    await signInWithGitHub(page, "/acme/payments/registry");
    await expect(page.getByText("No templates yet")).toBeVisible();
    await expect(page.getByText("Templates appear here as Bind finds logging statements in your code and new shapes in your logs.")).toBeVisible();
    await expect(page.getByRole("link", { name: "Install the SDK" })).toHaveAttribute("href", "/acme/payments/onboarding/install");
    await expect(templates(page)).toHaveCount(0);
  });

  test("shows loading, then a failure with a retry that recovers, on the list and on a template", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/registry");
    await expect(templates(page).getByRole("listitem")).toHaveCount(STOREFRONT_ORDER.length);

    await setConditions(page, { fail_next: 1, delay_ms: 1500 });
    await page.reload();
    await expect(page.getByRole("status").filter({ hasText: "Loading templates" })).toBeVisible();
    const alert = page.getByRole("alert");
    await expect(alert).toContainText("Bind can't reach its API");
    await expect(alert).toContainText("/v1/projects/prj_fx_storefront/registry/templates answered 503 (registry_unavailable). The registry did not answer.");
    await expect(templates(page)).toHaveCount(0);
    await page.getByRole("button", { name: "Try again" }).click();
    await expect(page.getByRole("status").filter({ hasText: "Loading templates" })).toBeVisible();
    await expect(templates(page).getByRole("listitem")).toHaveCount(STOREFRONT_ORDER.length);
    await expect(page.getByRole("alert")).toHaveCount(0);

    await setConditions(page, { fail_next: 1, delay_ms: 1500 });
    await page.goto("/acme/storefront/registry/templates/tpl_fxCartAbandoned");
    await expect(page.getByRole("status").filter({ hasText: "Loading the template" })).toBeVisible();
    await expect(page.getByRole("alert")).toContainText("/v1/projects/prj_fx_storefront/registry/templates/tpl_fxCartAbandoned answered 503");
    await page.getByRole("button", { name: "Try again" }).click();
    await expect(page.getByRole("status").filter({ hasText: "Loading the template" })).toBeVisible();
    await expect(page.getByRole("heading", { level: 1 })).toHaveText("cart {cart_id} abandoned after {minutes} minutes");
    await expect(page.getByRole("list", { name: "Samples" }).getByRole("listitem")).toHaveCount(6);
  });

  test("fits a phone and narrow desktop without clipping or scrolling sideways", async ({ page }, info) => {
    await page.setViewportSize({ width: 780, height: 844 });
    await signInWithGitHub(page, "/acme/storefront/registry");
    await expect(templates(page).getByRole("listitem")).toHaveCount(STOREFRONT_ORDER.length);
    await expectNoSideScroll(page);
    const heartbeat = templates(page).getByRole("listitem").first();
    const listBox = await templates(page).boundingBox();
    const firstSeenBox = await fact(heartbeat, "First seen").boundingBox();
    expect(listBox && firstSeenBox && firstSeenBox.x + firstSeenBox.width, "facts stay inside the list at tablet width").toBeLessThanOrEqual(
      (listBox?.x ?? 0) + (listBox?.width ?? 0),
    );

    await page.setViewportSize({ width: 390, height: 844 });
    await expectNoSideScroll(page);
    await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-phone-registry.png`, fullPage: true });

    await templates(page).getByRole("link", { name: "search {query} returned {hits} hits" }).click();
    const longSample = page.getByRole("list", { name: "Samples" }).getByRole("listitem").first();
    await expect(longSample).toContainText("very long query about walnut shelves");
    await expectNoSideScroll(page);
    const box = await longSample.boundingBox();
    expect(box && box.x + box.width, "the long sample stays inside the viewport").toBeLessThanOrEqual(390);
    await page.screenshot({ path: `${SCREENSHOTS}/${info.project.name}-phone-template.png`, fullPage: true });
  });
});
