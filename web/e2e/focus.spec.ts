import { expect, test, type Page } from "@playwright/test";
import { signInWithGitHub, stopsWithoutFocusIndicator } from "./helpers.ts";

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
});
