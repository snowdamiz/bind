import { readdirSync, readFileSync } from "node:fs";
import { expect, test, type Locator } from "@playwright/test";
import { FIXTURE_URL, SITE_URL } from "../playwright.config.ts";

const PROPS = ["background-color", "border-color", "color", "box-shadow", "outline-style", "outline-width", "outline-color", "outline-offset", "height", "border-radius"];
const look = (el: Locator) => el.evaluate((node, props) => Object.fromEntries(props.map((p) => [p, getComputedStyle(node).getPropertyValue(p)])), PROPS);

for (const colorScheme of ["light", "dark"] as const) {
  test(`a focused secondary button looks the same on the app and the site in ${colorScheme}`, async ({ browser }) => {
    const context = await browser.newContext({ colorScheme });
    const app = await context.newPage();
    await app.goto(`${FIXTURE_URL}/login`);
    const appButton = app.getByRole("button", { name: "Email me a sign-in link" });
    const site = await context.newPage();
    await site.goto(`${SITE_URL}/`);
    const siteButton = site.getByRole("link", { name: "See how it works" }).first();

    for (const [page, el] of [[app, appButton], [site, siteButton]] as const) {
      await page.keyboard.press("Tab");
      await el.focus();
      await expect(el).toBeFocused();
    }
    const [a, s] = [await look(appButton), await look(siteButton)];
    expect(s).toEqual(a);
    expect(a["outline-style"]).toBe("solid");
    await context.close();
  });
}

const builtCss = (dir: string) =>
  readdirSync(new URL(dir, import.meta.url))
    .filter((file) => file.endsWith(".css"))
    .map((file) => readFileSync(new URL(dir + file, import.meta.url), "utf8"))
    .join("");

function layerBlock(css: string, name: string): string {
  const start = css.indexOf(`@layer ${name}{`);
  let depth = 0;
  for (let i = start; start >= 0 && i < css.length; i++) {
    if (css[i] === "{") depth++;
    else if (css[i] === "}" && --depth === 0) return css.slice(start, i + 1);
  }
  return "";
}

test("the app and the site ship the same tokens and the same layer order", () => {
  const [app, site] = [builtCss("../dist/assets/"), builtCss("../site/dist/_astro/")];
  for (const css of [app, site]) {
    expect([...css.matchAll(/@layer ([\w-]+)\{/g)].map((m) => m[1])).toEqual(["base", "components", "utilities"]);
    expect(css).not.toContain("light-dark(");
  }
  const tokens = (css: string) => [...css.matchAll(/(?:@media \(prefers-color-scheme:dark\)\{)?:root\{[^}]*\}/g)].map((m) => m[0]).join("");
  expect(tokens(app).length).toBeGreaterThan(1000);
  expect(tokens(site)).toBe(tokens(app));
  for (const layer of ["base", "components", "utilities"]) {
    expect(layerBlock(app, layer).length, `the app ships @layer ${layer}`).toBeGreaterThan(100);
    expect(layerBlock(site, layer), `@layer ${layer} is byte-identical`).toBe(layerBlock(app, layer));
  }
});
