import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";
import { stopsWithoutFocusIndicator } from "../../e2e/helpers.ts";
import { appSignIn, siteUrl } from "../src/domain.ts";

declare global {
  interface Window {
    cspViolations: string[];
  }
}

const dist = new URL("../dist/", import.meta.url);
const FIGURE = "One logging statement, from source to dashboard";
const CHROME_ON_A_1440X900_LAPTOP = [1440, 789] as const;
const CHROME_ON_A_1366X768_LAPTOP = [1366, 657] as const;
const SAFARI_ON_A_390X844_IPHONE = [390, 664] as const;

async function watchCsp(page: Page) {
  await page.addInitScript(() => {
    const seen: string[] = [];
    window.cspViolations = seen;
    document.addEventListener("securitypolicyviolation", (e) => seen.push(`${e.effectiveDirective} ${e.blockedURI}`));
  });
  return () => page.evaluate(() => window.cspViolations);
}

async function settled(page: Page) {
  await page.evaluate(() => document.fonts.ready);
  await page.waitForFunction(() => document.getAnimations().every((a) => a.playState === "finished"));
}

async function hydrated(page: Page) {
  await expect(page.locator("astro-island")).toHaveCount(1);
  await expect(page.locator("astro-island")).not.toHaveAttribute("ssr");
}

for (const [colorScheme, asset] of [
  ["light", "/brand/logo.svg"],
  ["dark", "/brand/logo-inverse.svg"],
] as const) {
  test.describe(`${colorScheme} theme`, () => {
    test.use({ colorScheme });

    test(`the landing page shows ${asset}, passes axe and hydrates its island under the CSP`, async ({ page }, info) => {
      const violations = await watchCsp(page);
      await page.goto("/");
      await expect(page.locator('meta[http-equiv="content-security-policy"]')).toHaveAttribute("content", /script-src 'self' 'sha256-/);
      await expect(page.getByRole("heading", { level: 1, name: "Logging with a schema from your source code." })).toBeVisible();

      const logo = page.getByRole("img", { name: "dipper", exact: true });
      await expect(logo).toHaveCount(1);
      await expect
        .poll(() => logo.evaluate((img: HTMLImageElement) => (img.complete && img.naturalWidth > 0 ? new URL(img.currentSrc).pathname : "not loaded")))
        .toBe(asset);

      await hydrated(page);
      const figure = page.getByRole("figure", { name: FIGURE });
      await figure.getByRole("button", { name: /^order_id/ }).click();
      await expect(figure).toHaveAttribute("data-focus", "order_id");
      await page.mouse.move(0, 0);

      await settled(page);
      const { violations: axe } = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"]).analyze();
      expect(axe.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`)).toEqual([]);
      expect(await violations()).toEqual([]);
      await page.screenshot({ path: `test-results/screens/${info.project.name}-${colorScheme}-site.png`, fullPage: true });
    });
  });
}

const textUnder12px = (page: Page) =>
  page.evaluate(() => {
    const scopes = [...document.querySelectorAll("figure, #spec pre, #drift pre")];
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    const small: string[] = [];
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const el = node.parentElement;
      if (!el || !node.textContent?.trim() || !el.checkVisibility({ visibilityProperty: true })) continue;
      const style = getComputedStyle(el);
      if (!scopes.some((scope) => scope.contains(el)) && !style.fontFamily.includes("Mono")) continue;
      if (parseFloat(style.fontSize) < 12) small.push(`${style.fontSize} "${node.textContent.trim().slice(0, 32)}"`);
    }
    return small;
  });

const horizontalOverflow = (page: Page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);

for (const [width, height] of [
  [1440, 900],
  CHROME_ON_A_1440X900_LAPTOP,
  CHROME_ON_A_1366X768_LAPTOP,
  [1280, 720],
  [1024, 768],
  [768, 1024],
] as const) {
  test(`the hero is exactly one screen with its figure whole at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const figure = await page.getByRole("figure", { name: FIGURE }).boundingBox();
    const next = await page.locator("main > section").nth(1).boundingBox();
    const start = await page.locator("main").getByRole("link", { name: "Get started" }).first().boundingBox();
    expect(figure, "the figure renders").not.toBeNull();
    expect(figure!.y, "the figure starts on screen").toBeGreaterThanOrEqual(0);
    expect(figure!.y + figure!.height, "the figure ends above the fold").toBeLessThanOrEqual(height);
    expect(next!.y, "nothing of the next section shows").toBeGreaterThanOrEqual(height);
    expect(start!.y + start!.height, "the call to action is on screen").toBeLessThanOrEqual(height);
    expect(await horizontalOverflow(page)).toBe(0);
  });
}

for (const [width, height, figureOnFirstScreen] of [
  [900, 700, true],
  [768, 700, true],
  [...SAFARI_ON_A_390X844_IPHONE, true],
  [360, 640, true],
  [667, 375, false],
] as const) {
  test(`in a single column the first screen holds the claim, both calls to action and the plate, and the figure follows directly${figureOnFirstScreen ? ", starting on that screen," : " below the fold"} at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const hero = page.locator("main > section").first();
    const plate = hero.locator("p", { has: page.getByText("The GitHub install can only read.", { exact: true }) });
    for (const part of [
      hero.getByRole("heading", { level: 1 }),
      hero.getByText(/^Connect a GitHub repo/),
      hero.getByRole("link", { name: "Get started" }),
      hero.getByRole("link", { name: "See how it works" }),
      plate,
    ]) {
      const box = await part.boundingBox();
      expect(box!.y + box!.height, `${await part.textContent()} ends on the first screen`).toBeLessThanOrEqual(height);
    }
    const plateBox = await plate.boundingBox();
    const figure = await hero.getByRole("figure", { name: FIGURE }).boundingBox();
    expect(figure!.y - (plateBox!.y + plateBox!.height), "the figure follows the plate directly, one grid gap below").toBeLessThanOrEqual(32);
    if (figureOnFirstScreen) expect(figure!.y, "the figure starts on the first screen").toBeLessThan(height);
  });
}

for (const [width, height] of [
  SAFARI_ON_A_390X844_IPHONE,
  [360, 640],
  [320, 568],
] as const) {
  test(`the figure, the listings and all code read at 12px or more, with 44px toggles and no sideways scroll, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    expect(await horizontalOverflow(page)).toBe(0);
    expect(await textUnder12px(page)).toEqual([]);

    const figure = page.getByRole("figure", { name: FIGURE });
    const box = async (name: RegExp) => (await figure.getByRole("button", { name }).boundingBox())!;
    for (const name of [/^order_id/, /^cents/, /^ms/]) {
      const toggle = await box(name);
      expect(toggle.height, `${name} toggle height`).toBeGreaterThanOrEqual(44);
      expect(toggle.width, `${name} toggle width`).toBeGreaterThanOrEqual(44);
    }
    const holes = await figure.evaluate((el) =>
      ["order_id", "cents", "ms"].map((f) => [...el.querySelectorAll(`[data-f=${f}]`)].slice(0, 2).map((hole) => Math.round(hole.getBoundingClientRect().left))),
    );
    for (const [source, shape] of holes) expect(shape, "each field sits under its hole").toBe(source);
    const home = await page.getByRole("banner").getByRole("link").first().boundingBox();
    expect(home!.height, "the header's home link").toBeGreaterThanOrEqual(44);
  });
}

test("every section after the hero is as tall as its content, even on a tall screen", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 2000 });
  await page.goto("/");
  await settled(page);
  const stretched = await page.locator("main > section").evaluateAll((sections) =>
    sections.slice(1).flatMap((section) => {
      const height = section.getBoundingClientRect().height;
      return height >= window.innerHeight ? [`${section.getAttribute("aria-labelledby")} is ${Math.round(height)}px`] : [];
    }),
  );
  expect(stretched).toEqual([]);
});

for (const [width, height] of [
  [1440, 900],
  [390, 844],
] as const) {
  test(`the h1 and every h2 are set at a display step, and each h3 is smaller than its section's h2, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const { steps, headings } = await page.evaluate(() => {
      const probe = document.body.appendChild(document.createElement("p"));
      const steps = ["2xs", "xs", "sm", "md", "lg", "xl"].map((step) => {
        probe.style.fontSize = `var(--text-display-${step})`;
        return getComputedStyle(probe).fontSize;
      });
      probe.remove();
      const headings = [...document.querySelectorAll("h1, h2, h3")].map((h) => ({
        level: h.tagName,
        text: (h.textContent ?? "").trim().slice(0, 32),
        size: getComputedStyle(h).fontSize,
        h2: h.tagName === "H3" ? getComputedStyle(h.closest("section")!.querySelector("h2")!).fontSize : null,
      }));
      return { steps, headings };
    });
    expect(headings.filter((h) => h.level !== "H3" && !steps.includes(h.size)).map((h) => `${h.level} "${h.text}" at ${h.size}`), `off the steps ${steps.join(", ")}`).toEqual([]);
    expect(headings.filter((h) => h.h2 !== null && parseFloat(h.size) >= parseFloat(h.h2)).map((h) => `${h.level} "${h.text}" at ${h.size}, its h2 at ${h.h2}`)).toEqual([]);
  });
}

test("no text on the page is set in a slant the loaded faces do not have", async ({ page }) => {
  await page.goto("/");
  await settled(page);
  const slanted = await page.evaluate(() =>
    [...document.querySelectorAll("body *")]
      .filter((el) => getComputedStyle(el).fontStyle !== "normal" && [...el.childNodes].some((n) => n.nodeType === Node.TEXT_NODE && n.textContent?.trim()))
      .map((el) => `${el.tagName.toLowerCase()} "${(el.textContent ?? "").trim().slice(0, 40)}"`),
  );
  expect(slanted).toEqual([]);
});

test("an in-page link stops below the sticky header", async ({ page }) => {
  await page.goto("/#dashboards");
  const header = await page.getByRole("banner").boundingBox();
  await expect.poll(async () => (await page.getByText("Dashboards", { exact: true }).boundingBox())!.y).toBeGreaterThanOrEqual(header!.y + header!.height);
  await page.goto("/");
  await page.keyboard.press(test.info().project.name.includes("webkit") ? "Alt+Tab" : "Tab");
  await page.keyboard.press("Enter");
  await expect(page.getByRole("main")).toBeFocused();
  await expect.poll(async () => (await page.getByRole("main").boundingBox())!.y, "the skip link stops main below the header").toBeGreaterThanOrEqual(header!.y + header!.height);
  const title = await page.getByRole("heading", { level: 1 }).boundingBox();
  expect(title!.y, "the skip link leaves the hero's title in view").toBeGreaterThanOrEqual(header!.y + header!.height);
});

test("every call to action goes to the app's sign-in, and the page names the four read permissions", async ({ page }) => {
  await page.goto("/");
  for (const name of ["Get started", "Sign in"]) {
    const links = page.getByRole("link", { name, exact: true });
    await expect(links).toHaveCount(2);
    for (const link of await links.all()) await expect(link).toHaveAttribute("href", appSignIn);
  }
  await expect(page.getByRole("link", { name: /docs/i })).toHaveCount(0);

  const permissions = page.getByRole("table", { name: "The permissions the dipper GitHub App holds" });
  await expect(permissions.getByRole("row")).toHaveCount(5);
  for (const name of ["Contents", "Pull requests", "Deployments", "Metadata"]) {
    await expect(permissions.getByRole("row", { name: `${name} Read`, exact: true })).toBeVisible();
  }
  const sheet = permissions.locator("..");
  for (const [term, value] of [
    ["Write permission", "None"],
    ["Opens pull requests", "Never"],
    ["Commits to your repo", "Never"],
  ] as const) {
    await expect(permissions.getByText(term)).toHaveCount(0);
    await expect(sheet.getByRole("term").filter({ hasText: term })).toBeVisible();
    await expect(sheet.getByRole("definition").filter({ has: page.getByText(value, { exact: true }) }).first()).toBeVisible();
  }
  await expect(page.getByText("One price per GB ingested. AI included. Unlimited seats.").first()).toBeVisible();
});

test("the closing call to action is its own section, and the footer holds only links and the copyright", async ({ page }) => {
  await page.goto("/");
  const closing = page.getByRole("region", { name: "dipper reads your repo before your first log line arrives." });
  await expect(closing.getByRole("link", { name: "Get started" })).toHaveCount(1);
  await expect(closing.getByRole("link", { name: "Sign in" })).toHaveCount(1);
  const footer = page.getByRole("contentinfo");
  await expect(footer.getByRole("heading")).toHaveCount(0);
  await expect(footer.getByRole("link", { name: /Get started|Sign in/ })).toHaveCount(0);
  await expect(footer.getByRole("navigation", { name: "Sections" }).getByRole("link")).toHaveCount(5);
  await expect(footer.getByText(`© ${new Date().getFullYear()} dipper`, { exact: true })).toBeVisible();
});

for (const colorScheme of ["light", "dark"] as const) {
  test.describe(`${colorScheme} theme accent`, () => {
    test.use({ colorScheme });

    test("the two Get started buttons are the only accent fills on the page, and they match", async ({ page }) => {
      await page.goto("/");
      await settled(page);
      await page.mouse.move(0, 0);
      const accent = await page.evaluate(() => {
        const probe = document.body.appendChild(document.createElement("i"));
        probe.style.backgroundColor = "var(--color-accent)";
        const fill = getComputedStyle(probe).backgroundColor;
        probe.remove();
        return fill;
      });
      const filled = await page
        .locator("a, button")
        .evaluateAll(
          (els, fill) =>
            els
              .filter((el) => getComputedStyle(el).backgroundColor === fill)
              .map((el) => {
                const style = getComputedStyle(el);
                return { name: el.textContent?.trim(), look: [style.color, style.borderTopColor, style.boxShadow, style.height].join(" | ") };
              }),
          accent,
        );
      expect(filled.map((b) => b.name)).toEqual(["Get started", "Get started"]);
      expect(filled[1]!.look, "the closing button looks like the hero's").toBe(filled[0]!.look);
    });
  });
}

test("a field in the figure pins by click and by keyboard, and lights its match in every row", async ({ page }) => {
  await page.goto("/");
  await hydrated(page);
  const figure = page.getByRole("figure", { name: FIGURE });
  const cents = figure.getByRole("button", { name: /^cents/ });
  const ms = figure.getByRole("button", { name: /^ms/ });
  await expect(cents).toHaveAttribute("aria-pressed", "false");

  await cents.click();
  await expect(cents).toHaveAttribute("aria-pressed", "true");
  await expect(figure).toHaveAttribute("data-focus", "cents");
  await ms.click();
  await expect(cents).toHaveAttribute("aria-pressed", "false");
  await expect(ms).toHaveAttribute("aria-pressed", "true");
  await ms.click();
  await expect(ms).toHaveAttribute("aria-pressed", "false");
  await page.mouse.move(0, 0);
  await expect(figure).not.toHaveAttribute("data-focus");

  await cents.focus();
  await page.keyboard.press("Enter");
  await expect(cents).toHaveAttribute("aria-pressed", "true");
  await page.keyboard.press("Space");
  await expect(cents).toHaveAttribute("aria-pressed", "false");
  await page.keyboard.press("Space");
  await expect(cents).toHaveAttribute("aria-pressed", "true");
  await cents.blur();
  await expect(figure).toHaveAttribute("data-focus", "cents");
});

test("pinning a field tells a screen reader its path from the source to the chart", async ({ page }) => {
  await page.goto("/");
  await hydrated(page);
  const figure = page.getByRole("figure", { name: FIGURE });
  const status = figure.getByRole("status");
  await expect(status).toHaveText("");

  await figure.getByRole("button", { name: /^cents/ }).click();
  await expect(status).toHaveText("cents: from ${cents} in the source, an int field, charted as sum(cents).");
  await figure.getByRole("button", { name: /^order_id/ }).click();
  await expect(status).toHaveText("order_id: from ${order.id} in the source, a string field, not charted.");
  await figure.getByRole("button", { name: /^ms/ }).focus();
  await page.keyboard.press("Enter");
  await expect(status).toHaveText("ms: from ${ms} in the source, an int field, charted as p95(ms).");
  await page.keyboard.press("Enter");
  await expect(status).toHaveText("");
});

test("the dashboard row shows a tile for each charted query", async ({ page }) => {
  await page.goto("/");
  const figure = page.getByRole("figure", { name: FIGURE });
  for (const query of ["count(order.paid)", "sum(cents)", "p95(ms)"]) await expect(figure.getByText(query, { exact: true }), query).toBeVisible();
});

test("the page's motion is the hero entrance and the figure's draw-in, settled by 1.5s, and Replay runs it again", async ({ page }) => {
  await page.goto("/");
  await hydrated(page);
  const animated = await page.evaluate(() => {
    const ms = (list: string) => list.split(",").map((v) => parseFloat(v) * (v.trim().endsWith("ms") ? 1 : 1000));
    const hero = document.querySelector("main > section");
    return [...document.querySelectorAll("*")].flatMap((el) =>
      [null, "::before", "::after"].flatMap((pseudo) => {
        const style = getComputedStyle(el, pseudo);
        if (style.animationName === "none") return [];
        const [durations, delays] = [ms(style.animationDuration), ms(style.animationDelay)];
        return [{ inHero: Boolean(hero?.contains(el)), end: Math.max(...durations.map((d, i) => d + (delays[i] ?? delays[0] ?? 0))) }];
      }),
    );
  });
  expect(animated.length).toBeGreaterThan(0);
  expect(animated.filter((a) => !a.inHero)).toEqual([]);
  expect(Math.max(...animated.map((a) => a.end))).toBeLessThanOrEqual(1500);

  await settled(page);
  const figure = page.getByRole("figure", { name: FIGURE });
  await figure.getByRole("button", { name: "Replay" }).focus();
  await page.keyboard.press("Enter");
  const running = await figure.evaluate((el) =>
    el
      .getAnimations({ subtree: true })
      .filter((a): a is CSSAnimation => a instanceof CSSAnimation && a.playState === "running")
      .map((a) => a.animationName),
  );
  expect(running.some((name) => /hole-in/.test(name)), `hole-in among ${running.join(", ")}`).toBe(true);
  expect(running.some((name) => /drop-in/.test(name)), `drop-in among ${running.join(", ")}`).toBe(true);
  await settled(page);
});

test.describe("reduced motion", () => {
  test.use({ reducedMotion: "reduce" });

  test("the figure renders finished, with nothing animating and no Replay", async ({ page }) => {
    await page.goto("/");
    await hydrated(page);
    expect(await page.evaluate(() => document.getAnimations().length)).toBe(0);
    const figure = page.getByRole("figure", { name: FIGURE });
    for (const name of [/^order_id/, /^cents/, /^ms/]) await expect(figure.getByRole("button", { name })).toHaveCSS("opacity", "1");
    await expect(figure.getByRole("button", { name: "Replay" })).toBeHidden();
    await expect(page.getByRole("heading", { level: 1 })).toHaveCSS("opacity", "1");
  });
});

async function walkLandingPage(page: Page, browserName: string) {
  await page.goto("/");
  await hydrated(page);
  await settled(page);
  expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);
}

test("every keyboard stop on the landing page shows a whole focus indicator on top, to the last link", async ({ page, browserName }) => {
  await walkLandingPage(page, browserName);
});

test.describe("phone", () => {
  test.use({ viewport: { width: 390, height: 844 } });

  test("every keyboard stop on the landing page shows a whole focus indicator on top, to the last link", async ({ page, browserName }) => {
    await walkLandingPage(page, browserName);
  });
});

test("the site serves the shared brand favicon", async ({ page, request }) => {
  await page.goto("/");
  await expect(page.locator('link[rel="icon"]')).toHaveAttribute("href", "/brand/favicon.svg");
  const response = await request.get("/brand/favicon.svg");
  expect(response.status()).toBe(200);
  expect(response.headers()["content-type"]).toContain("image/svg+xml");
  expect(await response.text()).toContain("<title>dipper</title>");
});

test("the preview server sends frame-ancestors 'none' as a header", async ({ request }) => {
  const response = await request.get("/");
  expect(response.headers()["content-security-policy"]).toBe("frame-ancestors 'none'");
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

test("the built page names its canonical URL and a share card from its own title and description", () => {
  const html = readFileSync(new URL("index.html", dist), "utf8");
  const tags = [...html.matchAll(/<(?:meta|link)\b([^>]*)>/g)].map(([, attrs]) => Object.fromEntries([...(attrs ?? "").matchAll(/([\w:-]+)="([^"]*)"/g)].map(([, k, v]) => [k, v])));
  const title = /<title>([^<]*)<\/title>/.exec(html)?.[1];
  const description = tags.find((tag) => tag.name === "description")?.content;
  expect(title).toBeTruthy();
  expect(description).toBeTruthy();
  const url = `${siteUrl}/`;
  expect(tags.filter((tag) => tag.rel === "canonical").map((tag) => tag.href)).toEqual([url]);
  const share = Object.fromEntries(tags.filter((tag) => tag.property?.startsWith("og:") || tag.name?.startsWith("twitter:")).map((tag) => [tag.property ?? tag.name, tag.content]));
  expect(share).toEqual({ "og:type": "website", "og:title": title, "og:description": description, "og:url": url, "twitter:card": "summary" });
});

test("the built site ships no Vite manifest and requests nothing from another origin", () => {
  expect(existsSync(new URL("index.html", dist))).toBe(true);
  expect(existsSync(new URL(".vite/", dist))).toBe(false);
  const html = readFileSync(new URL("index.html", dist), "utf8").replace(/<link rel="canonical"[^>]*>/g, "");
  const external = [...html.matchAll(/\b(?:src|href|srcset)="(https?:[^"]+)"/g)].map((m) => m[1]).filter((url) => url !== appSignIn);
  expect(external).toEqual([]);
});
