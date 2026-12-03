import { createHash } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { gzipSync } from "node:zlib";
import { expect, test, type Page } from "@playwright/test";
import { generateHydrationScript } from "@solidjs/web";
import { focusVisible, stopsWithoutFocusIndicator } from "../../e2e/helpers.ts";
import { PHONE, scriptRequests, scrollThrough, settled } from "./helpers.ts";

const menuButton = (page: Page) => page.getByRole("banner").getByRole("button", { name: "Menu" });
const menu = (page: Page) => page.getByRole("navigation", { name: "Menu" });

for (const how of ["click", "tap"] as const) {
  test.describe(`phone menu opened by a ${how}`, () => {
    test.use({ viewport: PHONE, hasTouch: how === "tap" });

    test("shows no ring, then Tab enters it with one, Shift+Tab goes back to its button, and Escape gives focus back to that button, with the page left in place", async ({ page }) => {
      const tab = test.info().project.name.includes("webkit") ? "Alt+Tab" : "Tab";
      await page.goto("/");
      await settled(page);
      await page.evaluate(() => window.scrollTo(0, 3000));
      await expect.poll(() => page.evaluate(() => window.scrollY)).toBe(3000);
      const box = (await menuButton(page).boundingBox())!;
      const [x, y] = [box.x + box.width / 2, box.y + box.height / 2];
      await (how === "tap" ? page.touchscreen.tap(x, y) : page.mouse.click(x, y));
      await expect(menu(page)).toBeVisible();
      expect(await focusVisible(page), "rings after the press").toEqual([]);
      await page.keyboard.press(tab);
      await expect(menu(page).getByRole("link").first()).toBeFocused();
      await expect(menu(page), "open with focus in it").toBeVisible();
      expect(await page.evaluate(() => window.scrollY), "the page stayed where it was").toBe(3000);
      expect(await focusVisible(page)).toEqual(['a "How it works"']);
      await page.keyboard.press(`Shift+${tab}`);
      await expect(menuButton(page)).toBeFocused();
      await expect(menu(page), "open with focus back on its button").toBeVisible();
      await page.keyboard.press(tab);
      await page.keyboard.press("Escape");
      await expect(menu(page)).toBeHidden();
      await expect(menuButton(page)).toBeFocused();
      expect(await page.evaluate(() => window.scrollY), "the page stayed where it was").toBe(3000);
    });
  });
}

test.describe("phone menu", () => {
  test.use({ viewport: PHONE });

  test.beforeEach(async ({ page }) => {
    await page.goto("/");
    await settled(page);
  });

  test("its button opens it, and a tap outside it closes it", async ({ page }) => {
    await menuButton(page).click();
    await expect(menu(page)).toBeVisible();
    await page.mouse.click(PHONE.width / 2, PHONE.height - 120);
    await expect(menu(page)).toBeHidden();
  });

  test("Escape closes it and gives focus back to its button", async ({ page }) => {
    await menuButton(page).focus();
    await page.keyboard.press("Enter");
    await expect(menu(page)).toBeVisible();
    await page.keyboard.press(test.info().project.name.includes("webkit") ? "Alt+Tab" : "Tab");
    await expect(menu(page).getByRole("link").first()).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(menu(page)).toBeHidden();
    await expect(menuButton(page)).toBeFocused();
  });

  test("pressing one of its links closes it and goes to that section", async ({ page }) => {
    await menuButton(page).click();
    await menu(page).getByRole("link", { name: "Drift" }).click();
    await expect(menu(page)).toBeHidden();
    await expect(page).toHaveURL(/#drift$/);
    await expect(page.locator("#drift-title")).toBeInViewport();
  });

  test("scrolling the page closes it", async ({ page }) => {
    await menuButton(page).click();
    await expect(menu(page)).toBeVisible();
    await page.mouse.move(PHONE.width / 2, PHONE.height - 120);
    await page.mouse.wheel(0, 600);
    await expect(menu(page)).toBeHidden();
  });

  test("Tab past its last item closes it, and moving focus between its items or back to its button keeps it open", async ({ page }) => {
    const tab = test.info().project.name.includes("webkit") ? "Alt+Tab" : "Tab";
    await menuButton(page).focus();
    await page.keyboard.press("Enter");
    const items = menu(page).locator("a, button");
    await page.keyboard.press(tab);
    await expect(items.first()).toBeFocused();
    await page.keyboard.press(`Shift+${tab}`);
    await expect(menuButton(page)).toBeFocused();
    await expect(menu(page), "open with focus back on its button").toBeVisible();
    for (const item of await items.all()) {
      await page.keyboard.press(tab);
      await expect(item).toBeFocused();
      await expect(menu(page), `open with focus on ${await item.textContent()}`).toBeVisible();
    }
    await page.keyboard.press(tab);
    await expect(menu(page)).toBeHidden();
    expect(await page.evaluate(() => document.activeElement?.closest("[popover]") ?? null), "focus left the menu").toBeNull();
  });

  test("on a short landscape screen it ends above the bottom edge and scrolls inside, staying open, to its last row", async ({ page }) => {
    const short = { width: 568, height: 320 };
    await page.setViewportSize(short);
    await menuButton(page).click();
    const box = (await menu(page).boundingBox())!;
    expect(box.y + box.height, "the panel's bottom edge").toBeLessThanOrEqual(short.height);
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.mouse.wheel(0, 600);
    const theme = menu(page).getByRole("button", { name: "Dark theme" });
    await expect(theme).toBeInViewport({ ratio: 1 });
    await expect(menu(page), "open after a scroll inside it").toBeVisible();
    expect(await page.evaluate(() => scrollY), "the page behind it did not scroll").toBe(0);
    const pressed = await theme.getAttribute("aria-pressed");
    await theme.click();
    await expect(theme).not.toHaveAttribute("aria-pressed", pressed!);
  });

  test("on a short landscape screen each of its rows shows a whole focus ring as Tab scrolls it", async ({ page, browserName }) => {
    await page.setViewportSize({ width: 568, height: 320 });
    await menuButton(page).focus();
    await page.keyboard.press("Enter");
    expect(await stopsWithoutFocusIndicator(page, browserName, "#site-menu")).toEqual([]);
  });

  test("its rows, the links and the theme switch alike, share one size, shape, type and hover", async ({ page }) => {
    await menuButton(page).click();
    const rows = await menu(page).locator("a, button").all();
    const looks = [];
    for (const row of rows) {
      await row.hover();
      looks.push(
        await row.evaluate((el) => {
          const s = getComputedStyle(el);
          const { height } = el.getBoundingClientRect();
          return { height, padding: s.padding, radius: s.borderRadius, font: `${s.fontSize} ${s.fontWeight} ${s.fontFamily}`, color: s.color, hover: s.backgroundColor };
        }),
      );
    }
    expect(rows.length).toBeGreaterThan(2);
    for (const [i, look] of looks.entries()) expect(look, await rows[i]!.textContent() ?? "").toEqual(looks[0]);
  });

  test("widening the window past the menu's breakpoint closes it, so narrowing again shows it closed", async ({ page }) => {
    await menuButton(page).click();
    await expect(menu(page)).toBeVisible();
    await page.setViewportSize({ width: 1024, height: 768 });
    await expect(menuButton(page)).toBeHidden();
    // A real rotation paints the wide layout before it turns back.
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
    await page.setViewportSize(PHONE);
    await expect(menuButton(page)).toBeVisible();
    await expect(menu(page)).toBeHidden();
  });
});

for (const [width, height] of [
  [1440, 900],
  [1024, 768],
  [390, 844],
  [320, 568],
] as const) {
  test(`the page runs one script, the theme script, under 2 KB over the wire, and nothing inline, at ${width}x${height}`, async ({ page, request }) => {
    const scripts = scriptRequests(page);
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    await scrollThrough(page);
    await page.waitForLoadState("networkidle");
    expect(scripts).toHaveLength(1);
    expect(scripts[0]).toMatch(/\/theme\.[\w-]+\.js$/);
    const script = await (await request.get(scripts[0] ?? "")).body();
    expect(gzipSync(script).byteLength, "theme.js gzipped, so its comments cost next to nothing").toBeLessThan(2048);
    const inline = await page.locator("script:not([src])").count();
    expect(inline, "inline scripts").toBe(0);
  });
}

const dist = new URL("../dist/", import.meta.url);

test("the build ships only the scripts its pages load, and no page's CSP admits Solid's hydration script", () => {
  const pages = readdirSync(dist, { recursive: true, encoding: "utf8" }).filter((file) => file.endsWith(".html"));
  const html = pages.map((file) => readFileSync(new URL(file, dist), "utf8"));
  const scripts = readdirSync(new URL("_astro/", dist)).filter((file) => file.endsWith(".js"));
  expect(scripts.filter((file) => !html.some((page) => page.includes(`/_astro/${file}`)))).toEqual([]);
  const hydration = /<script[^>]*>([\s\S]*?)<\/script>/.exec(generateHydrationScript())?.[1] ?? "";
  const hash = `'sha256-${createHash("sha256").update(hydration).digest("base64")}'`;
  expect(hydration).not.toBe("");
  expect(html.filter((page) => page.includes(hash))).toEqual([]);
});
