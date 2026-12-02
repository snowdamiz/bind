import { expect, test } from "@playwright/test";
import { signInWithGitHub, stopsWithoutFocusIndicator } from "./helpers.ts";

test("every keyboard stop on sign-in and in the shell shows a focus indicator", async ({ page, browserName }) => {
  await page.goto("/login");
  expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);

  await signInWithGitHub(page, "/acme/storefront/logs");
  await page.reload();
  expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);
});
