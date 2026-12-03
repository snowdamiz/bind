import { expect, test, type Locator, type Page } from "@playwright/test";
import { focusVisible, latestLink, signInWithGitHub, switcher, uniqueEmail } from "./helpers.ts";

test("an email link opened in a second tab signs in, and the first tab continues by itself", async ({ page, context, request }) => {
  await page.goto("/acme/payments/logs");
  await expect(page).toHaveURL("/login?return_to=%2Facme%2Fpayments%2Flogs");

  const email = uniqueEmail("tab");
  await page.getByLabel("Work email").fill(email);
  await page.getByRole("button", { name: "Email me a sign-in link" }).click();
  await expect(page.getByRole("heading", { name: "Check your inbox" })).toBeFocused();
  await expect(page.getByText(email)).toBeVisible();

  const link = await latestLink(request, email);
  const mailTab = await context.newPage();
  await mailTab.goto(link);
  await expect(mailTab).toHaveURL("/acme/payments/logs");
  await expect(mailTab.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();

  await expect(page).toHaveURL("/acme/payments/logs", { timeout: 10_000 });
  await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
  await expect(switcher(page)).toContainText("Payments API");
  await expect(page.getByText(email).filter({ visible: true }).first()).toBeVisible();
});

test("a link opened in another browser does not sign in, and stays usable where it was asked for", async ({ page, browser, request }) => {
  await page.goto("/login");
  const email = uniqueEmail("other-browser");
  await page.getByLabel("Work email").fill(email);
  await page.getByRole("button", { name: "Email me a sign-in link" }).click();
  const link = await latestLink(request, email);

  const elsewhere = await browser.newContext();
  const stranger = await elsewhere.newPage();
  await stranger.goto(link);
  await expect(stranger.getByRole("heading", { name: "Open the link in the browser you asked from" })).toBeVisible();
  await expect(stranger).toHaveURL("/login/confirm");
  await elsewhere.close();

  await page.goto(link);
  await expect(page).toHaveURL("/acme/storefront/dashboards");
});

test("a used link says it no longer works", async ({ page, request }) => {
  await page.goto("/login");
  const email = uniqueEmail("reuse");
  await page.getByLabel("Work email").fill(email);
  await page.getByRole("button", { name: "Email me a sign-in link" }).click();
  const link = await latestLink(request, email);

  await page.goto(link);
  await expect(page.getByRole("heading", { name: "Dashboards", level: 1 })).toBeVisible();
  await page.goto(link);
  await expect(page.getByRole("heading", { name: "This link no longer works" })).toBeVisible();
});

const REFUSED = "Too many sign-in links were requested for this address. Wait an hour, or continue with GitHub.";
const FAILED = "dipper could not send the link. Check your connection and try again.";

test("a refused request shows the API's message and its fix under the field, as the field's description", async ({ page }) => {
  await page.goto("/login");
  const field = page.getByLabel("Work email");
  await field.fill(uniqueEmail("x+ratelimited"));
  await page.getByRole("button", { name: "Email me a sign-in link" }).click();
  await expect(field).toBeFocused();
  await expect(field).toHaveAttribute("aria-invalid", "true");
  await expect(field).toHaveAccessibleDescription(REFUSED);
  await expect(page.locator(`[id="${await field.getAttribute("aria-describedby")}"]`)).toBeVisible();
  await expect(page.getByRole("alert")).toHaveText(REFUSED);
});

type How = "click" | "tap" | "keyboard";

async function press(page: Page, how: How, target: Locator) {
  if (how === "tap") await target.tap();
  else if (how === "click") await target.click();
  else {
    await target.focus();
    await page.keyboard.press("Enter");
  }
}

async function failRequests(page: Page) {
  const held = { count: 0, release: () => {} };
  const released = new Promise<void>((resolve) => (held.release = resolve));
  await page.route("**/v1/auth/email", async (route) => {
    held.count++;
    await released;
    await route.fulfill({ status: 500, body: "" });
  });
  return held;
}

const frames = (page: Page) => page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));

for (const how of ["click", "tap", "keyboard", "Enter in the field"] as const) {
  test.describe(`sending the link by ${how}`, () => {
    test.use({ hasTouch: how === "tap" });
    const ring = how === "keyboard" || how === "Enter in the field";

    test(`keeps focus while it sends, and a server error moves focus to the field ${ring ? "with" : "without"} a ring, which reads out the message`, async ({ page, browserName }) => {
      await page.goto("/login");
      const field = page.getByLabel("Work email");
      await field.fill(uniqueEmail("server-error"));
      const held = await failRequests(page);
      if (how === "Enter in the field") await page.keyboard.press("Enter");
      else await press(page, how, page.getByRole("button", { name: "Email me a sign-in link" }));

      const sending = page.getByRole("button", { name: "Sending link…" });
      await expect(sending, "the button reads as unavailable while it sends").toHaveAttribute("aria-disabled", "true");
      await frames(page);
      // WebKit focuses no button on a click or tap.
      const holder = how === "Enter in the field" ? field : how === "keyboard" || browserName === "chromium" ? sending : null;
      if (holder) expect(await holder.evaluate((el) => el === document.activeElement), "focus stays where the press left it").toBe(true);

      held.release();
      await expect(field).toBeFocused();
      await expect(field).toHaveAttribute("aria-invalid", "true");
      await expect(field).toHaveAccessibleDescription(FAILED);
      await expect(page.getByRole("alert")).toHaveText(FAILED);
      expect(await focusVisible(page)).toEqual(ring ? ['input ""'] : []);
    });
  });
}

test("a second press while the link sends sends no second request", async ({ page }) => {
  await page.goto("/login");
  const field = page.getByLabel("Work email");
  await field.fill(uniqueEmail("server-error"));
  const held = await failRequests(page);
  await page.keyboard.press("Enter");
  const sending = page.getByRole("button", { name: "Sending link…" });
  await expect(sending).toHaveAttribute("aria-disabled", "true");
  await page.keyboard.press("Enter");
  await sending.click({ force: true });
  await page.waitForTimeout(300);
  expect(held.count).toBe(1);
  held.release();
  await expect(page.getByRole("alert")).toHaveText(FAILED);
  await expect(page.getByRole("button", { name: "Email me a sign-in link" })).not.toHaveAttribute("aria-disabled");
});

for (const how of ["click", "tap", "keyboard"] as const) {
  test.describe(`"Use a different email" by ${how}`, () => {
    test.use({ hasTouch: how === "tap" });

    test(`brings back the field holding the email, focused ${how === "keyboard" ? "with" : "without"} a ring`, async ({ page }) => {
      await page.goto("/login");
      const email = uniqueEmail("back");
      await page.getByLabel("Work email").fill(email);
      await page.keyboard.press("Enter");
      await expect(page.getByRole("heading", { name: "Check your inbox" })).toBeFocused();
      await press(page, how, page.getByRole("button", { name: "Use a different email" }));
      const field = page.getByLabel("Work email");
      await expect(field).toBeFocused();
      await expect(field).toHaveValue(email);
      expect(await focusVisible(page)).toEqual(how === "keyboard" ? ['input ""'] : []);
    });
  });
}

test("GitHub sign-in returns to the page that asked for it", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/alerts");
  await expect(page).toHaveURL("/acme/storefront/alerts");
  await expect(page.getByRole("heading", { name: "Alerts", level: 1 })).toBeVisible();
  await expect(page.getByText("Ada Lovelace").filter({ visible: true })).toBeVisible();
});

test("signing out ends the session for every tab", async ({ page, context }) => {
  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.getByRole("button", { name: "Sign out" }).click();
  await expect(page).toHaveURL("/login");

  const other = await context.newPage();
  await other.goto("/acme/storefront/logs");
  await expect(other).toHaveURL("/login?return_to=%2Facme%2Fstorefront%2Flogs");
});
