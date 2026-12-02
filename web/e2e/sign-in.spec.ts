import { expect, test } from "@playwright/test";
import { latestLink, signInWithGitHub, switcher, uniqueEmail } from "./helpers.ts";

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
  await expect(page.getByText(email).first()).toBeVisible();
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

test("a refused request shows the API's message and its fix", async ({ page }) => {
  await page.goto("/login");
  await page.getByLabel("Work email").fill(uniqueEmail("x+ratelimited"));
  await page.getByRole("button", { name: "Email me a sign-in link" }).click();
  await expect(page.getByText("Too many sign-in links were requested for this address. Wait an hour, or continue with GitHub.")).toBeVisible();
  await expect(page.getByLabel("Work email")).toHaveAttribute("aria-invalid", "true");
});

test("GitHub sign-in returns to the page that asked for it", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/alerts");
  await expect(page).toHaveURL("/acme/storefront/alerts");
  await expect(page.getByRole("heading", { name: "Alerts", level: 1 })).toBeVisible();
  await expect(page.getByText("Ada Lovelace")).toBeVisible();
});

test("signing out ends the session for every tab", async ({ page, context }) => {
  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.getByRole("button", { name: "Sign out" }).click();
  await expect(page).toHaveURL("/login");

  const other = await context.newPage();
  await other.goto("/acme/storefront/logs");
  await expect(other).toHaveURL("/login?return_to=%2Facme%2Fstorefront%2Flogs");
});
