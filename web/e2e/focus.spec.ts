import { expect, test, type Page } from "@playwright/test";
import { focusVisible, menuButton, menuSheet, signInWithGitHub, stopsWithoutFocusIndicator } from "./helpers.ts";

async function walkSignInAndShell(page: Page, browserName: string) {
  await page.goto("/login");
  expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);

  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.reload();
  expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);
}

test("every keyboard stop on sign-in and in the shell shows a whole focus indicator", async ({ page, browserName }) => {
  await walkSignInAndShell(page, browserName);
});

test.describe("phone", () => {
  test.use({ viewport: { width: 390, height: 844 } });

  test("every keyboard stop on sign-in and in the shell shows a whole focus indicator", async ({ page, browserName }) => {
    await walkSignInAndShell(page, browserName);
  });

  for (const viewport of [{ width: 390, height: 844 }, { width: 667, height: 375 }]) {
    test(`at ${viewport.width}x${viewport.height} the menu button opens the sheet from the keyboard, and every stop in it shows a whole focus indicator without leaving it`, async ({ page, browserName }) => {
      await page.setViewportSize(viewport);
      const tab = browserName === "webkit" ? "Alt+Tab" : "Tab";
      await signInWithGitHub(page, "/acme/storefront/logs");
      await page.reload();
      await page.keyboard.press(tab);
      await page.keyboard.press(tab);
      await expect(menuButton(page)).toBeFocused();
      await page.keyboard.press("Enter");
      const sheet = menuSheet(page);
      await expect(sheet).toBeVisible();
      await expect(sheet.getByRole("link", { name: "Logs" })).toBeFocused();

      await sheet.getByRole("img", { name: "dipper" }).click();
      expect(await stopsWithoutFocusIndicator(page, browserName, "dialog[open]")).toEqual([]);
      expect(await page.evaluate(() => document.activeElement === document.body || document.activeElement?.closest("dialog[open]") !== null), "Tab never reaches the page behind the sheet").toBe(true);
    });
  }

  test("when Tab wraps, WebKit stops on the sheet itself, and the sheet shows its whole focus ring on screen", async ({ page, browserName }) => {
    test.skip(browserName !== "webkit", "Chromium never stops on the sheet itself");
    await signInWithGitHub(page, "/acme/storefront/logs");
    await menuButton(page).focus();
    await page.keyboard.press("Enter");
    const sheet = menuSheet(page);
    await expect(sheet.getByRole("link", { name: "Logs" })).toBeFocused();
    for (let i = 0; i < 20 && !(await sheet.evaluate((el) => el === document.activeElement)); i++) await page.keyboard.press("Alt+Tab");
    expect(await focusVisible(page)).toEqual(['dialog "Menu"']);
    // Tab can reach the sheet within 40ms of Enter, before its slide-in ends.
    await sheet.evaluate((el) => Promise.allSettled(el.getAnimations().map((animation) => animation.finished)));
    const outside = await sheet.evaluate((el) => {
      const style = getComputedStyle(el);
      const reach = Math.max(0, parseFloat(style.outlineWidth) + parseFloat(style.outlineOffset));
      const box = el.getBoundingClientRect();
      const { clientWidth, clientHeight } = document.documentElement;
      return { left: -(box.left - reach), top: -(box.top - reach), right: box.right + reach - clientWidth, bottom: box.bottom + reach - clientHeight };
    });
    expect(Object.entries(outside).filter(([, by]) => by > 0.5), "edges of the ring past the screen").toEqual([]);
  });
});

test("at 1280x400 every stop in the scrolling sidebar shows a whole focus ring, forward and back", async ({ page, browserName }) => {
  await page.setViewportSize({ width: 1280, height: 400 });
  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.reload();
  expect(await page.getByRole("complementary").evaluate((el) => el.scrollHeight > el.clientHeight), "the sidebar scrolls").toBe(true);
  expect.soft(await stopsWithoutFocusIndicator(page, browserName), "forward").toEqual([]);
  expect(await stopsWithoutFocusIndicator(page, browserName, ":root", "backward"), "backward").toEqual([]);
});
