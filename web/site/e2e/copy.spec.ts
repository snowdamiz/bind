import { readFileSync } from "node:fs";
import { expect, test } from "@playwright/test";
import { hero, PHONE } from "./helpers.ts";

const dist = new URL("../dist/", import.meta.url);

test("the hero says dipper is coming soon, and that agents turn log shapes, not every line, into typed events", async ({ page }) => {
  await page.goto("/");
  await expect(hero(page).getByText("Coming soon. dipper reads your repo, then agents turn log shapes into typed events and build dashboards.", { exact: true })).toBeVisible();
});

test("the dashboards copy says the agent repairs a chart whose field went away", async ({ page }) => {
  await page.goto("/");
  await expect(page.locator("#agent")).toContainText("a chart whose field went away");
  await expect(page.locator("#agent")).not.toContainText("broken chart");
});

test("the stack line names one Node SDK for Node.js, Bun and Deno, and a Swift SDK", async ({ page }) => {
  await page.goto("/");
  const main = page.getByRole("main");
  await expect(main).toContainText("Node SDK");
  await expect(main).toContainText("Swift SDK");
  await expect(main).not.toContainText("SDKs for");
});

test("the nav's Pricing link lands on the pricing section, and parser ownership and the stack sit in a section of their own", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/");
  await page.getByRole("banner").getByRole("navigation", { name: "Main" }).getByRole("link", { name: "Pricing" }).click();
  const pricing = page.getByRole("region", { name: "One price per GB ingested." });
  await expect(page).toHaveURL(/#pricing$/);
  await expect(pricing.getByRole("heading", { level: 2 })).toBeInViewport();
  for (const other of ["Each parser is a spec with tests", "Node SDK", "events.d.ts"]) await expect(pricing, other).not.toContainText(other);
  const keep = page.locator("main > section").filter({ hasText: "Each parser is a spec with tests" });
  await expect(keep).toHaveCount(1);
  await expect(keep.getByRole("heading", { level: 2 })).toHaveCount(1);
  await expect(keep).toContainText("Node SDK");
});

test("integration names are text, and the only brand mark is GitHub's, drawn in pure black or white", async ({ page }) => {
  for (const [colorScheme, fill] of [
    ["light", "rgb(0, 0, 0)"],
    ["dark", "rgb(255, 255, 255)"],
  ] as const) {
    await page.emulateMedia({ colorScheme });
    await page.goto("/");
    const stack = page.locator("main [data-mock]").filter({ hasText: "OpenTelemetry" });
    await expect(stack).toHaveCount(1);
    await expect(stack.locator("svg")).toHaveCount(0);
    const marks = page.locator("[data-mark]");
    expect(await marks.count()).toBeGreaterThanOrEqual(3);
    expect(new Set(await marks.evaluateAll((els) => els.map((el) => el.getAttribute("data-mark"))))).toEqual(new Set(["github"]));
    expect(new Set(await marks.locator("path").evaluateAll((paths) => paths.map((p) => getComputedStyle(p).fill)))).toEqual(new Set([fill]));
  }
});

test("the footer links to a credits page that carries Lucide's license once and the trademark notices", async ({ page }) => {
  await page.goto("/");
  await page.getByRole("contentinfo").getByRole("link", { name: "Credits" }).click();
  await expect(page).toHaveURL(/\/credits\/?$/);
  const main = page.getByRole("main");
  await expect(main.getByRole("heading", { level: 1 })).toHaveText("Credits");
  await expect(main.getByText("Copyright (c) 2026 Lucide Icons and Contributors")).toHaveCount(1);
  await expect(main.getByText("Copyright (c) 2013-present Cole Bemis")).toHaveCount(1);
  await expect(main).toContainText("Node.js is a trademark of the OpenJS Foundation.");
  await expect(main).toContainText("GitHub");
  await expect(main).toContainText("OpenTelemetry");
});

test("the built pages carry no per-icon license comments", () => {
  for (const page of ["index.html", "credits/index.html"]) expect(readFileSync(new URL(page, dist), "utf8"), page).not.toContain("@license");
});

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE, { width: 320, height: 568 }]) {
  test(`"fair-use" never breaks across two lines, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const tops = await page.locator("#pricing").evaluate((section) => {
      const walker = document.createTreeWalker(section, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const at = node.textContent!.indexOf("fair-use");
        if (at < 0) continue;
        const range = document.createRange();
        range.setStart(node, at);
        range.setEnd(node, at + "fair-use".length);
        return [...new Set([...range.getClientRects()].map((r) => Math.round(r.top)))];
      }
      return [];
    });
    expect(tops, "the line tops of the word").toHaveLength(1);
  });
}
