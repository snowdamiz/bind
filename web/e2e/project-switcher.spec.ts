import { expect, test } from "@playwright/test";
import { signInWithGitHub, switcher } from "./helpers.ts";

test("switching projects round-trips through the URL, reload and history", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/logs");
  await expect(switcher(page)).toContainText("Storefront");

  await switcher(page).click();
  await page.getByRole("link", { name: "Payments API" }).click();
  await expect(page).toHaveURL("/acme/payments/logs");
  await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
  await expect(switcher(page)).toContainText("Payments API");
  await expect(page).toHaveTitle("Logs · Payments API · Logturn");

  await page.reload();
  await expect(switcher(page)).toContainText("Payments API");

  await page.goBack();
  await expect(page).toHaveURL("/acme/storefront/logs");
  await expect(switcher(page)).toContainText("Storefront");
  await page.goForward();
  await expect(switcher(page)).toContainText("Payments API");

  await switcher(page).click();
  await page.getByRole("link", { name: "iOS app" }).click();
  await expect(page).toHaveURL("/night-shift/ios-app/logs");
  await expect(switcher(page)).toContainText("Night Shift Labs");

  await page.goto("/");
  await expect(page).toHaveURL("/night-shift/ios-app/dashboards");

  await switcher(page).click();
  await page.getByRole("link", { name: "Storefront" }).click();
  await expect(page).toHaveURL("/acme/storefront/dashboards");
  await expect(switcher(page)).toContainText("Storefront");
});

test("the switcher works from the keyboard and gives focus back", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/chat");

  await switcher(page).focus();
  await page.keyboard.press("Enter");
  await expect(switcher(page)).toHaveAttribute("aria-expanded", "true");
  const current = page.getByRole("link", { name: "Storefront" });
  await expect(current).toBeFocused();
  await expect(current).toHaveAttribute("aria-current", "true");

  await page.keyboard.press("ArrowDown");
  await expect(page.getByRole("link", { name: "Payments API" })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(switcher(page)).toHaveAttribute("aria-expanded", "false");
  await expect(switcher(page)).toBeFocused();

  await page.keyboard.press("Enter");
  await page.keyboard.press("End");
  await expect(page.getByRole("link", { name: "iOS app" })).toBeFocused();
  await page.keyboard.press("Enter");
  await expect(page).toHaveURL("/night-shift/ios-app/chat");
  await expect(switcher(page)).toHaveAttribute("aria-expanded", "false");
  await expect(switcher(page)).toBeFocused();
});

test("an unknown project keeps the shell and offers the switcher", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.goto("/acme/does-not-exist/logs");
  await expect(page.getByRole("heading", { name: "Project not found" })).toBeVisible();
  await switcher(page).click();
  await page.getByRole("link", { name: "Payments API" }).click();
  await expect(page).toHaveURL("/acme/payments/logs");
});

test("the project root opens dashboards, and an org opens its first project", async ({ page }) => {
  await signInWithGitHub(page, "/acme/payments");
  await expect(page).toHaveURL("/acme/payments/dashboards");
  await page.goto("/night-shift");
  await expect(page).toHaveURL("/night-shift/ios-app/dashboards");
});
