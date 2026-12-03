import { expect, test, type Page } from "@playwright/test";
import { menuButton, openMenu, signInWithGitHub } from "../../e2e/helpers.ts";
import { FIXTURE_URL } from "../../playwright.config.ts";

// Each page inlines the logo more than once, and each copy must draw from its own parts.
async function idProblems(page: Page) {
  return page.evaluate(() => {
    const ids = [...document.querySelectorAll("[id]")].map((el) => el.id);
    const repeated = ids.filter((id, i) => ids.indexOf(id) !== i).map((id) => `id "${id}" repeats`);
    const dangling = [...document.querySelectorAll("use")]
      .filter((use) => !use.ownerSVGElement?.contains(document.getElementById(use.getAttribute("href")!.slice(1))))
      .map((use) => `<use href="${use.getAttribute("href")}"> points outside its own logo`);
    return { problems: [...repeated, ...dangling], logos: document.querySelectorAll("svg[aria-label=dipper]").length };
  });
}

for (const path of ["/", "/credits/"]) {
  test(`no id repeats on ${path}, and each inlined logo draws from its own copy`, async ({ page }) => {
    await page.goto(path);
    const { problems, logos } = await idProblems(page);
    expect(logos, "logos on the page").toBeGreaterThan(1);
    expect(problems).toEqual([]);
  });
}

for (const viewport of [
  { width: 1280, height: 800 },
  { width: 390, height: 844 },
]) {
  test(`no id repeats in the app shell at ${viewport.width}x${viewport.height}, with its menu open on phones`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await signInWithGitHub(page, `${FIXTURE_URL}/acme/storefront/logs`);
    if (await menuButton(page).isVisible()) await openMenu(page);
    const { problems, logos } = await idProblems(page);
    expect(logos, "logos in the shell").toBeGreaterThan(1);
    expect(problems).toEqual([]);
  });
}
