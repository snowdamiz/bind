import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Locator, type Page } from "@playwright/test";
import { stopsWithoutFocusIndicator } from "../../e2e/helpers.ts";
import { appSignIn, siteUrl } from "../src/domain.ts";

declare global {
  interface Window {
    cspViolations: string[];
  }
}

const dist = new URL("../dist/", import.meta.url);
const CHROME_ON_A_1440X900_LAPTOP = [1440, 789] as const;
const CHROME_ON_A_1366X768_LAPTOP = [1366, 657] as const;
const SAFARI_ON_A_390X844_IPHONE = [390, 664] as const;
const H1 = "Your source code is the schema.";

async function watchCsp(page: Page) {
  await page.addInitScript(() => {
    const seen: string[] = [];
    window.cspViolations = seen;
    document.addEventListener("securitypolicyviolation", (e) => seen.push(`${e.effectiveDirective} ${e.blockedURI}`));
  });
  return () => page.evaluate(() => window.cspViolations);
}

// Scroll-linked animations never finish on their own, so only the document-timeline ones have to settle.
async function settled(page: Page) {
  await page.evaluate(() => document.fonts.ready);
  await page.waitForFunction(() => document.getAnimations().every((a) => a.timeline !== document.timeline || a.playState === "finished"));
}

const hero = (page: Page) => page.locator("main > section").first();
const closing = (page: Page) => page.getByRole("region", { name: "Connect a repo, then send your first line." });
const plate = (page: Page) => hero(page).locator("[data-mock]").filter({ hasText: "dipper GitHub App" });
const codeCard = (page: Page) => hero(page).locator("[data-mock]").filter({ hasText: "logging statements indexed" });
const dashboard = (page: Page) => hero(page).locator("[data-mock]").filter({ hasText: "Built by the dashboard agent" });

const PHONE = { width: 390, height: 844 };
const menuButton = (page: Page) => page.getByRole("banner").getByRole("button", { name: "Menu" });

// docs/brand.md: the mark is ink on a light surface and white on a dark one.
const BRAND_INK = { light: "rgb(28, 29, 32)", dark: "rgb(255, 255, 255)" };
const logoFill = (logo: Locator) => logo.evaluate((svg) => getComputedStyle(svg.querySelector("g") ?? svg).fill);

for (const colorScheme of ["light", "dark"] as const) {
  test.describe(`${colorScheme} theme`, () => {
    test.use({ colorScheme });

    for (const { width, height } of [{ width: 1440, height: 900 }, PHONE]) {
      test(`at ${width}x${height} the landing page draws its logo in the brand's ${colorScheme}-surface ink, passes axe and runs under the CSP`, async ({ page }, info) => {
        await page.setViewportSize({ width, height });
        const violations = await watchCsp(page);
        await page.goto("/");
        await expect(page.locator('meta[http-equiv="content-security-policy"]')).toHaveAttribute("content", /script-src 'self'/);
        await expect(page.getByRole("heading", { level: 1, name: H1 })).toBeVisible();

        const logo = page.getByRole("banner").getByRole("img", { name: "dipper", exact: true });
        await expect(logo).toHaveCount(1);
        expect(await logoFill(logo)).toBe(BRAND_INK[colorScheme]);

        await settled(page);
        const { violations: axe } = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"]).analyze();
        expect(axe.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`)).toEqual([]);
        expect(await violations()).toEqual([]);
        await page.screenshot({ path: `test-results/screens/${info.project.name}-${colorScheme}-${width}-site.png`, fullPage: true });
      });
    }
  });
}

const pageInk = (page: Page) => page.evaluate(() => getComputedStyle(document.body).backgroundColor);
const themeToggle = (page: Page) => page.getByRole("banner").getByRole("button", { name: "Dark theme" });

test.describe("theme toggle", () => {
  test.use({ colorScheme: "light" });

  test("the header's toggle turns the page dark before the body renders on the next visit, and turning it back follows the system again", async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    // Records the theme at the moment the body is parsed, which is before anything on the page paints.
    await page.addInitScript(() => {
      new MutationObserver((_, observer) => {
        if (!document.body) return;
        document.documentElement.dataset.atBody = document.documentElement.dataset.theme ?? "unset";
        observer.disconnect();
      }).observe(document, { childList: true, subtree: true });
    });
    await page.goto("/");
    const light = await pageInk(page);
    await expect(themeToggle(page)).toHaveAttribute("aria-pressed", "false");

    await themeToggle(page).click();
    await expect(themeToggle(page)).toHaveAttribute("aria-pressed", "true");
    const dark = await pageInk(page);
    expect(dark).not.toBe(light);
    expect(await logoFill(page.getByRole("banner").getByRole("img", { name: "dipper", exact: true }))).toBe(BRAND_INK.dark);

    await page.reload();
    await expect(page.locator("html")).toHaveAttribute("data-at-body", "dark");
    expect(await pageInk(page)).toBe(dark);
    await expect(themeToggle(page)).toHaveAttribute("aria-pressed", "true");

    await themeToggle(page).click();
    expect(await pageInk(page)).toBe(light);
    await page.emulateMedia({ colorScheme: "dark" });
    await expect.poll(() => pageInk(page)).toBe(dark);
    await expect(themeToggle(page)).toHaveAttribute("aria-pressed", "true");
  });

  test("another open tab follows a theme chosen in this one, and back to the system's", async ({ context }) => {
    const [here, there] = [await context.newPage(), await context.newPage()];
    for (const page of [here, there]) {
      await page.setViewportSize({ width: 1440, height: 900 });
      await page.goto("/");
    }
    const light = await pageInk(there);
    await themeToggle(here).click();
    await expect(themeToggle(there)).toHaveAttribute("aria-pressed", "true");
    await expect.poll(() => pageInk(there)).toBe(await pageInk(here));
    expect(await pageInk(there)).not.toBe(light);
    await themeToggle(here).click();
    await expect(themeToggle(there)).toHaveAttribute("aria-pressed", "false");
    await expect.poll(() => pageInk(there)).toBe(light);
  });

  test("on a phone the menu holds the switch, and it shows the stored theme", async ({ page }) => {
    await page.addInitScript(() => localStorage.setItem("theme", "dark"));
    await page.setViewportSize(PHONE);
    await page.goto("/");
    await expect(themeToggle(page)).toBeHidden();
    await menuButton(page).click();
    const toggle = page.getByRole("navigation", { name: "Menu" }).getByRole("button", { name: "Dark theme" });
    await expect(toggle).toHaveAttribute("aria-pressed", "true");
    await toggle.click();
    await expect(toggle).toHaveAttribute("aria-pressed", "false");
    await expect(page.locator("html")).toHaveAttribute("data-theme", "light");
    await expect(toggle, "the menu stays open").toBeVisible();
  });

  test.describe("without JavaScript", () => {
    test.use({ javaScriptEnabled: false, colorScheme: "dark" });

    test("there is no toggle and the page follows the system", async ({ page }) => {
      await page.setViewportSize({ width: 1440, height: 900 });
      await page.goto("/");
      await expect(themeToggle(page)).toBeHidden();
      expect(await page.evaluate(() => {
        const canvas = document.createElement("canvas").getContext("2d");
        if (!canvas) return Number.NaN;
        canvas.fillStyle = getComputedStyle(document.body).backgroundColor;
        canvas.fillRect(0, 0, 1, 1);
        const [r = 0, g = 0, b = 0] = canvas.getImageData(0, 0, 1, 1).data;
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
      }), "the page's luminance").toBeLessThan(0.2);
      expect(await logoFill(page.getByRole("banner").getByRole("img", { name: "dipper", exact: true }))).toBe(BRAND_INK.dark);
    });
  });
});

const smallText = (page: Page, textMin = 16) =>
  page.evaluate((textMin) => {
    const small: string[] = [];
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const el = node.parentElement;
      if (!el || !node.textContent?.trim() || el.closest(".sr-only") || !el.checkVisibility({ visibilityProperty: true })) continue;
      const size = Math.round(parseFloat(getComputedStyle(el).fontSize) * el.currentCSSZoom * 10) / 10;
      const mock = Boolean(el.closest('[data-mock], [aria-hidden="true"], code, pre'));
      if (size < (mock ? 11 : textMin)) small.push(`${mock ? "mock" : "text"} at ${size}px "${node.textContent.trim().slice(0, 32)}"`);
    }
    return small;
  }, textMin);

for (const [width, height] of [
  [1440, 900],
  [1366, 768],
  [1280, 720],
  [1024, 768],
] as const) {
  test(`mock text reads at 11px or more at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    expect(await smallText(page, 0)).toEqual([]);
  });
}

const horizontalOverflow = (page: Page) => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);

async function bottomOf(part: Locator) {
  const box = await part.boundingBox();
  expect(box, `${await part.textContent()} renders`).not.toBeNull();
  return box!.y + box!.height;
}

for (const [width, height] of [
  [1440, 900],
  CHROME_ON_A_1440X900_LAPTOP,
  CHROME_ON_A_1366X768_LAPTOP,
  [1280, 720],
  [1024, 768],
  [768, 1024],
] as const) {
  test(`the first screen holds the claim, the lede, both calls to action and the read-only plate, and the pipeline and the dashboard start on it, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const section = hero(page);
    for (const part of [
      section.getByRole("heading", { level: 1 }),
      section.getByText("dipper reads your repo"),
      section.getByRole("link", { name: "Get started" }),
      section.getByRole("link", { name: "See how it works" }),
      plate(page),
    ]) {
      expect(await bottomOf(part), `${await part.textContent()} ends on the first screen`).toBeLessThanOrEqual(height);
    }
    for (const [name, part] of [["the code card", codeCard(page)], ["the dashboard", dashboard(page)]] as const) {
      expect((await part.boundingBox())!.y, `${name} starts on the first screen`).toBeLessThan(height);
    }
    expect(await horizontalOverflow(page)).toBe(0);
  });
}

for (const [width, height] of [SAFARI_ON_A_390X844_IPHONE, [360, 640]] as const) {
  test(`on a phone the first screen holds the claim, both calls to action and the plate, with the code starting below them, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const section = hero(page);
    for (const part of [section.getByRole("heading", { level: 1 }), section.getByRole("link", { name: "Get started" }), section.getByRole("link", { name: "See how it works" }), plate(page)]) {
      expect(await bottomOf(part), `${await part.textContent()} ends on the first screen`).toBeLessThanOrEqual(height);
    }
    await expect(page.getByRole("banner").getByRole("link", { name: "Get started" })).toBeVisible();
  });
}

for (const [width, height] of [SAFARI_ON_A_390X844_IPHONE, [360, 640], [320, 568]] as const) {
  test(`on a phone text reads at 16px, mocks at 11px, the menu and home link are 44px targets, and nothing scrolls sideways, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    expect(await horizontalOverflow(page)).toBe(0);
    expect(await smallText(page)).toEqual([]);
    const banner = page.getByRole("banner");
    const home = await banner.getByRole("link").first().boundingBox();
    expect(home!.height, "the header's home link").toBeGreaterThanOrEqual(44);
    const box = (await menuButton(page).boundingBox())!;
    expect(Math.min(box.width, box.height), "the menu button").toBeGreaterThanOrEqual(44);
    await menuButton(page).click();
    const links = page.getByRole("navigation", { name: "Menu" }).getByRole("link");
    await expect(links.first()).toBeVisible();
    expect(await smallText(page), "the open menu").toEqual([]);
    await page.keyboard.press("Escape");
    await expect(links.first()).toBeHidden();
  });
}

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE]) {
  test(`no digit appears in visible copy outside the product mocks, except the copyright year, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const withDigits = await page.evaluate(() => {
      const found: string[] = [];
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const el = node.parentElement;
        const text = node.textContent?.trim() ?? "";
        if (!el || !/\d/.test(text) || el.closest("[data-mock], .sr-only, script, style") || !el.checkVisibility({ visibilityProperty: true })) continue;
        found.push(text);
      }
      return found;
    });
    expect(withDigits).toEqual([`© ${new Date().getFullYear()} dipper`]);
  });
}

const wordCounts = (page: Page) =>
  page.evaluate(() => {
    const skip = "code, pre, kbd, samp, [data-mock], [aria-hidden=true], .sr-only, svg, canvas, script, style, template, noscript";
    const count = (root: Element, withButtons: boolean) => {
      const text: string[] = [];
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const el = node.parentElement;
        if (!el || el.closest(skip) || !el.checkVisibility({ visibilityProperty: true })) continue;
        if (!withButtons && el.closest("main a")) continue;
        text.push(node.textContent ?? "");
      }
      return text.join(" ").split(/\s+/).filter((w) => /[\p{L}\p{N}]/u.test(w)).length;
    };
    const [hero, ...sections] = [...document.querySelectorAll("main > section")];
    return {
      hero: count(hero!, false),
      sections: sections.map((s) => [s.getAttribute("aria-labelledby"), count(s, true)] as const),
      page: count(document.body, true),
    };
  });

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE]) {
  test(`the copy keeps its word budget: hero 25, each section 60, page 450, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const words = await wordCounts(page);
    expect(words.hero, "hero words, buttons aside").toBeLessThanOrEqual(25);
    expect(words.sections.length, "sections counted").toBeGreaterThanOrEqual(7);
    expect(words.sections.filter(([, n]) => n > 60)).toEqual([]);
    expect(words.page, "page words").toBeLessThanOrEqual(450);
  });
}

test("every section heading is one sentence of eight words or fewer", async ({ page }) => {
  await page.goto("/");
  const long = await page
    .locator("main > section h2")
    .evaluateAll((hs) => hs.map((h) => (h.textContent ?? "").trim()).filter((t) => t.split(/\s+/).length > 8 || /[.!?]\s+\S/.test(t)));
  expect(long).toEqual([]);
});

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
  [1280, 720],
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

test("an in-page link stops below the fixed header", async ({ page }) => {
  await page.goto("/#drift");
  const header = await page.getByRole("banner").boundingBox();
  await expect.poll(async () => (await page.locator("#drift-title").boundingBox())!.y).toBeGreaterThanOrEqual(header!.y + header!.height);
  await page.goto("/");
  await page.keyboard.press(test.info().project.name.includes("webkit") ? "Alt+Tab" : "Tab");
  await page.keyboard.press("Enter");
  await expect(page.getByRole("main")).toBeFocused();
  await expect.poll(async () => (await page.getByRole("main").boundingBox())!.y, "the skip link stops main below the header").toBeGreaterThanOrEqual(header!.y + header!.height);
  const title = await page.getByRole("heading", { level: 1 }).boundingBox();
  expect(title!.y, "the skip link leaves the hero's title in view").toBeGreaterThanOrEqual(header!.y + header!.height);
});

test("every call to action goes to the app's sign-in, Get started is in the header, the hero and the close, and the page names the four read permissions", async ({ page }) => {
  await page.goto("/");
  for (const name of ["Get started", "Sign in"]) {
    const links = page.getByRole("link", { name, exact: true });
    expect(await links.count(), name).toBeGreaterThanOrEqual(2);
    for (const link of await links.all()) await expect(link).toHaveAttribute("href", appSignIn);
  }
  for (const place of [page.getByRole("banner"), hero(page), closing(page)]) {
    await expect(place.getByRole("link", { name: "Get started", exact: true })).toBeVisible();
  }
  await expect(page.getByRole("link", { name: /docs/i })).toHaveCount(0);
  await expect(hero(page).getByText("The dipper GitHub App is read-only. It sees Contents, Pull requests, Metadata and Deployments.")).toBeAttached();
  const pricing = page.getByRole("region", { name: "One price per GB ingested." });
  await expect(pricing.getByText("AI included. Unlimited seats.", { exact: true })).toBeVisible();
});

test("the closing leads with three steps: the repo connected read-only, its statements indexed before any line, then the first order.paid line", async ({ page }) => {
  await page.goto("/");
  const steps = closing(page).locator("[data-mock]");
  await expect(steps).toHaveCount(3);
  await expect(steps.nth(0)).toContainText("Read-only");
  await expect(steps.nth(1)).toContainText(/\d+ logging statements\s*0 lines received/);
  await expect(steps.nth(2)).toContainText(/order\.paid.*order ord_\w+ paid \d+ in \d+ms/s);
  const title = (await closing(page).getByRole("heading", { level: 2 }).boundingBox())!;
  expect((await steps.nth(2).boundingBox())!.y, "the strip sits above the heading").toBeLessThan(title.y);
});

// The lowest contrast between a text's colour and any pixel behind its lines, read from screenshots with
// the text hidden. Axe skips text over a gradient.
async function lowestContrast(page: Page, text: Locator) {
  await text.scrollIntoViewIfNeeded();
  const { rows, ink } = await text.evaluate((el) => {
    const range = document.createRange();
    range.selectNodeContents(el);
    const probe = document.createElement("canvas").getContext("2d")!;
    probe.fillStyle = getComputedStyle(el).color;
    probe.fillRect(0, 0, 1, 1);
    (el as HTMLElement).style.color = "transparent";
    return { rows: [...range.getClientRects()].filter((r) => r.width > 1).map(({ x, y, width, height }) => ({ x, y, width, height })), ink: [...probe.getImageData(0, 0, 1, 1).data.slice(0, 3)] };
  });
  let lowest = Infinity;
  for (const clip of rows) {
    const png = await page.screenshot({ clip, animations: "disabled" });
    const behind = await page.evaluate(
      async ([src, ink]) => {
        const luminance = (rgb: number[]) => {
          const [r = 0, g = 0, b = 0] = rgb.map((v) => (v / 255 <= 0.04045 ? v / 255 / 12.92 : ((v / 255 + 0.055) / 1.055) ** 2.4));
          return 0.2126 * r + 0.7152 * g + 0.0722 * b;
        };
        const img = new Image();
        img.src = src;
        await img.decode();
        const canvas = document.createElement("canvas");
        [canvas.width, canvas.height] = [img.width, img.height];
        const context = canvas.getContext("2d")!;
        context.drawImage(img, 0, 0);
        const { data } = context.getImageData(0, 0, img.width, img.height);
        const text = luminance(ink);
        let min = Infinity;
        for (let i = 0; i < data.length; i += 4) {
          const ground = luminance([data[i]!, data[i + 1]!, data[i + 2]!]);
          min = Math.min(min, (Math.max(text, ground) + 0.05) / (Math.min(text, ground) + 0.05));
        }
        return min;
      },
      [`data:image/png;base64,${png.toString("base64")}`, ink] as const,
    );
    lowest = Math.min(lowest, behind);
  }
  return lowest;
}

for (const colorScheme of ["light", "dark"] as const) {
  for (const [width, height] of [[1440, 900], [767, 1024], [600, 960], [390, 844], [360, 640], [320, 568]] as const) {
    test(`the closing note reads at 4.5:1 or more against every pixel of the panel behind it, at ${width}x${height} in ${colorScheme}`, async ({ page }) => {
      await page.emulateMedia({ colorScheme, reducedMotion: "reduce" });
      await page.setViewportSize({ width, height });
      await page.goto("/");
      await settled(page);
      expect(await lowestContrast(page, closing(page).getByText(/^The GitHub install can only read/))).toBeGreaterThanOrEqual(4.5);
    });
  }
}

test("the closing call to action is its own section, and the footer holds only section links, the copyright and a link to the credits", async ({ page }) => {
  await page.goto("/");
  await expect(closing(page).getByRole("link", { name: "Get started" })).toHaveCount(1);
  await expect(closing(page).getByRole("link", { name: "Sign in" })).toHaveCount(1);
  const footer = page.getByRole("contentinfo");
  await expect(footer.getByRole("heading")).toHaveCount(0);
  await expect(footer.getByRole("link", { name: /Get started|Sign in/ })).toHaveCount(0);
  await expect(footer.getByRole("navigation", { name: "Sections" }).getByRole("link")).toHaveCount(3);
  await expect(footer.getByText(`© ${new Date().getFullYear()} dipper`)).toBeVisible();
  await expect(footer.getByRole("link", { name: "Credits" })).toHaveAttribute("href", "/credits/");
  await expect(footer.getByRole("link")).toHaveCount(1 + 3 + 1);
});

for (const colorScheme of ["light", "dark"] as const) {
  test.describe(`${colorScheme} theme calls to action`, () => {
    test.use({ colorScheme });

    test("every Get started is a filled button and every Sign in is not", async ({ page }) => {
      await page.goto("/");
      await settled(page);
      await page.mouse.move(0, 0);
      const fills = (name: string) =>
        page
          .getByRole("link", { name, exact: true })
          .evaluateAll((els) => els.filter((el) => el.checkVisibility()).map((el) => getComputedStyle(el).backgroundColor));
      const clear = ["rgba(0, 0, 0, 0)", "transparent"];
      expect((await fills("Get started")).filter((fill) => clear.includes(fill))).toEqual([]);
      expect((await fills("Sign in")).filter((fill) => !clear.includes(fill))).toEqual([]);
    });
  });
}

test("the hero's pipeline is one described picture: its drawing is hidden from screen readers and a sentence says what it shows", async ({ page }) => {
  await page.goto("/");
  const section = hero(page);
  await expect(section.getByText(/^The logging call /)).toHaveText(
    "The logging call log.info`order ${order.id} paid ${cents} in ${ms}ms` in src/orders/checkout.ts becomes the event order.paid, with a string order_id, an int cents and an int ms. " +
      "The dashboard agent charts Orders as count(order.paid), Revenue as sum(cents) / 100 and p95 duration as p95(ms) on a dashboard page named Checkout.",
  );
  const exposed = await section.locator("[data-mock], svg").evaluateAll((els) => els.filter((el) => !el.closest('[aria-hidden="true"]')).length);
  expect(exposed, "mocks and drawings outside aria-hidden").toBe(0);
  for (const title of ["Orders", "Revenue", "p95 duration"]) await expect(dashboard(page).getByText(title, { exact: true }).first(), title).toBeVisible();
});

// The sections that describe their pictures in words for screen readers, by their title's id.
const DESCRIBED = ["hero-title", "source-title", "runtime-title", "agent-title", "drift-title", "chat-title", "closing-title"];

for (const { width, height } of [{ width: 1440, height: 900 }, PHONE]) {
  test(`each section that describes its pictures keeps its description in its accessibility tree, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    const sections = page.locator("main > section");
    expect(await sections.evaluateAll((els) => els.map((el) => el.getAttribute("aria-labelledby"))), "the sections").toEqual(expect.arrayContaining(DESCRIBED));
    for (const section of await sections.all()) {
      const title = (await section.getAttribute("aria-labelledby"))!;
      const descriptions = (await section.locator(".sr-only").allTextContents()).map((text) => text.replace(/\s+/g, " ").trim()).filter(Boolean);
      if (DESCRIBED.includes(title)) expect(descriptions.length, `descriptions in the section titled #${title}`).toBeGreaterThan(0);
      const said = (await section.ariaSnapshot()).split("\n").flatMap((line) => {
        const text = /^\s*- paragraph: (.+)$/.exec(line)?.[1];
        return text ? [text.startsWith('"') ? (JSON.parse(text) as string) : text] : [];
      });
      for (const description of descriptions) expect(said, `#${title}: "${description.slice(0, 40)}…"`).toContain(description);
    }
  });
}

test("the page's motion is the hero entrance, settled by 3s, plus one scroll-linked moment in Drift", async ({ page }) => {
  await page.goto("/");
  const { animated, scrollLinked } = await page.evaluate(() => {
    const ms = (list: string) => list.split(",").map((v) => parseFloat(v) * (v.trim().endsWith("ms") ? 1 : 1000));
    const [heroEl, drift] = [document.querySelector("main > section"), document.querySelector("#drift")];
    const animated = [...document.querySelectorAll("*")].flatMap((el) =>
      [null, "::before", "::after"].flatMap((pseudo) => {
        const style = getComputedStyle(el, pseudo);
        if (style.animationName === "none") return [];
        const [durations, delays] = [ms(style.animationDuration), ms(style.animationDelay)];
        const scroll = (style as CSSStyleDeclaration & { animationTimeline?: string }).animationTimeline?.includes("view") ?? false;
        const where = heroEl?.contains(el) ? "hero" : drift?.contains(el) ? "drift" : el.tagName.toLowerCase();
        return [{ where, scroll, end: Math.max(...durations.map((d, i) => d + (delays[i] ?? delays[0] ?? 0))) }];
      }),
    );
    return { animated, scrollLinked: CSS.supports("animation-timeline: view()") };
  });
  const timed = animated.filter((a) => !a.scroll);
  expect(timed.length).toBeGreaterThan(0);
  expect(timed.filter((a) => a.where !== "hero").map((a) => a.where), "timed motion outside the hero").toEqual([]);
  expect(Math.max(...timed.map((a) => a.end))).toBeLessThanOrEqual(3000);
  const scrolled = animated.filter((a) => a.scroll);
  expect(scrolled.filter((a) => a.where !== "drift").map((a) => a.where), "scroll-linked motion outside Drift").toEqual([]);
  if (scrollLinked) expect(scrolled.length, "the Drift scroll moment").toBeGreaterThan(0);
  await settled(page);
});

test.describe("reduced motion", () => {
  test.use({ reducedMotion: "reduce" });

  test("the page renders finished, with nothing animating", async ({ page }) => {
    await page.goto("/");
    await settled(page);
    expect(await page.evaluate(() => document.getAnimations().length)).toBe(0);
    await expect(page.getByRole("heading", { level: 1 })).toHaveCSS("opacity", "1");
    for (const mock of await page.locator("[data-mock]").all()) await expect(mock).toHaveCSS("opacity", "1");
  });
});

async function walkLandingPage(page: Page, browserName: string) {
  await page.goto("/");
  await settled(page);
  expect(await stopsWithoutFocusIndicator(page, browserName)).toEqual([]);
}

test("every keyboard stop on the landing page shows a whole focus indicator on top, to the last link", async ({ page, browserName }) => {
  await walkLandingPage(page, browserName);
});

for (const viewport of [PHONE, { width: 360, height: 640 }]) {
  test.describe(`phone at ${viewport.width}x${viewport.height}`, () => {
    test.use({ viewport });

    test("every keyboard stop on the landing page shows a whole focus indicator on top, to the last link", async ({ page, browserName }) => {
      await walkLandingPage(page, browserName);
    });
  });
}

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
