import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";
import { stopsWithoutFocusIndicator } from "../../e2e/helpers.ts";
import { appSignIn } from "../src/domain.ts";

declare global {
  interface Window {
    cspViolations: string[];
  }
}

const dist = new URL("../dist/", import.meta.url);

async function watchCsp(page: Page) {
  await page.addInitScript(() => {
    const seen: string[] = [];
    window.cspViolations = seen;
    document.addEventListener("securitypolicyviolation", (e) => seen.push(`${e.effectiveDirective} ${e.blockedURI}`));
  });
  return () => page.evaluate(() => window.cspViolations);
}

for (const [colorScheme, asset] of [
  ["light", "/brand/logo.svg"],
  ["dark", "/brand/logo-inverse.svg"],
] as const) {
  test.describe(`${colorScheme} theme`, () => {
    test.use({ colorScheme });

    test(`the landing page shows ${asset}, passes axe and hydrates its island under the CSP`, async ({ page }, info) => {
      const violations = await watchCsp(page);
      const response = await page.goto("/");
      expect(response?.headers()["content-security-policy"]).toBe("frame-ancestors 'none'");
      await expect(page.locator('meta[http-equiv="content-security-policy"]')).toHaveAttribute("content", /script-src 'self' 'sha256-/);
      await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
      await expect(page.getByRole("link", { name: "Sign in" })).toHaveAttribute("href", appSignIn);

      const logo = page.getByRole("img", { name: "dipper", exact: true });
      await expect(logo).toHaveCount(1);
      await expect
        .poll(() => logo.evaluate((img: HTMLImageElement) => (img.complete && img.naturalWidth > 0 ? new URL(img.currentSrc).pathname : "not loaded")))
        .toBe(asset);

      const turn = page.getByRole("button", { name: "Turn it into fields" });
      await turn.scrollIntoViewIfNeeded();
      await expect(page.locator("astro-island")).not.toHaveAttribute("ssr");
      await turn.click();
      await expect(page.getByTestId("fields")).toContainText("latency_ms");
      await expect(page.getByRole("button", { name: "Show the raw line" })).toHaveAttribute("aria-pressed", "true");

      const { violations: axe } = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"]).analyze();
      expect(axe.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`)).toEqual([]);
      expect(await violations()).toEqual([]);
      await page.screenshot({ path: `test-results/screens/${info.project.name}-${colorScheme}-site.png`, fullPage: true });
    });
  });
}

test("every keyboard stop on the landing page shows a focus indicator", async ({ page, browserName }) => {
  await page.goto("/");
  expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);
});

test("the site serves the shared brand favicon", async ({ page, request }) => {
  await page.goto("/");
  await expect(page.locator('link[rel="icon"]')).toHaveAttribute("href", "/brand/favicon.svg");
  const response = await request.get("/brand/favicon.svg");
  expect(response.status()).toBe(200);
  expect(response.headers()["content-type"]).toContain("image/svg+xml");
  expect(await response.text()).toContain("<title>dipper</title>");
});

test("every inline script and style in the built site is allowed by its page's CSP", () => {
  const pages = readdirSync(dist, { recursive: true, encoding: "utf8" }).filter((file) => file.endsWith(".html"));
  expect(pages.length).toBeGreaterThan(0);
  const unhashed = pages.flatMap((file) => {
    const html = readFileSync(new URL(file, dist), "utf8");
    const policy = /http-equiv="content-security-policy" content="([^"]+)"/.exec(html)?.[1] ?? "";
    return [...html.matchAll(/<(script|style)(?![^>]*\bsrc=)[^>]*>([\s\S]*?)<\/\1>/g)]
      .map(([, tag, body]) => [tag, `'sha256-${createHash("sha256").update(body ?? "").digest("base64")}'`] as const)
      .filter(([, hash]) => !policy.includes(hash))
      .map(([tag, hash]) => `${file}: inline <${tag}> ${hash}`);
  });
  expect(unhashed).toEqual([]);
  expect(pages.filter((file) => / style="/.test(readFileSync(new URL(file, dist), "utf8")))).toEqual([]);
});

test("the built site ships no Vite manifest", () => {
  expect(existsSync(new URL("index.html", dist))).toBe(true);
  expect(existsSync(new URL(".vite/", dist))).toBe(false);
});
