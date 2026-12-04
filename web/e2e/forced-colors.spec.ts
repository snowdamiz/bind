import { expect, test, type Locator, type Page } from "@playwright/test";
import { SITE_URL } from "../playwright.config.ts";
import { openMenu, signInWithGitHub, switcher } from "./helpers.ts";

test.use({ forcedColors: "active" });

const edge = (el: Locator) =>
  el.evaluate((node) => {
    const style = getComputedStyle(node);
    return style.borderTopStyle === "none" ? `${style.outlineStyle} ${style.outlineWidth}` : `${style.borderTopStyle} ${style.borderTopWidth}`;
  });

const system = (page: Page, name: "Highlight" | "HighlightText") =>
  page.evaluate((name) => {
    const probe = document.body.appendChild(document.createElement("i"));
    probe.style.backgroundColor = name;
    const color = getComputedStyle(probe).backgroundColor;
    probe.remove();
    return color;
  }, name);
const highlight = (page: Page) => system(page, "Highlight");

type Readability = { onFill: number; ink: number };

async function measureReadability(page: Page, item: Locator): Promise<Readability> {
  const text = await item.evaluate((el) => {
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let node = walker.nextNode();
    while (node && !node.textContent?.trim()) node = walker.nextNode();
    const range = document.createRange();
    range.selectNodeContents(node!);
    const [r, b] = [range.getBoundingClientRect(), el.getBoundingClientRect()];
    return { x: r.x - b.x, y: r.y - b.y, width: r.width, height: r.height, boxWidth: b.width };
  });
  const png = (await item.screenshot()).toString("base64");
  const blank = await page.context().newPage();
  const read = await blank.evaluate(
    async ({ png, text }) => {
      const bytes = Uint8Array.from(atob(png), (c) => c.charCodeAt(0));
      const image = await createImageBitmap(new Blob([bytes], { type: "image/png" }));
      const canvas = new OffscreenCanvas(image.width, image.height);
      const context = canvas.getContext("2d")!;
      context.drawImage(image, 0, 0);
      const scale = image.width / text.boxWidth;
      const at = (x: number, y: number) => context.getImageData(Math.round(x * scale), Math.round(y * scale), 1, 1).data;
      const fill = at(4, text.y + text.height / 2);
      const pixels = context.getImageData(Math.round(text.x * scale), Math.round(text.y * scale), Math.round(text.width * scale), Math.round(text.height * scale)).data;
      let [onFill, ink, total] = [0, 0, 0];
      for (let i = 0; i < pixels.length; i += 4) {
        const distance = Math.max(...[0, 1, 2].map((c) => Math.abs(pixels[i + c]! - fill[c]!)));
        total++;
        if (distance <= 24) onFill++;
        if (distance >= 96) ink++;
      }
      return { onFill: onFill / total, ink: ink / total };
    },
    { png, text },
  );
  await blank.close();
  return read;
}

const readable = (read: Readability) => read.onFill >= 0.3 && read.ink >= 0.02;

const fills = (items: Locator) =>
  items.evaluateAll((els) => els.map((el) => ({ current: el.getAttribute("aria-current") === "true" || el.hasAttribute("data-active"), fill: getComputedStyle(el).backgroundColor })));

for (const colorScheme of ["light", "dark"] as const) {
  test.describe(`${colorScheme} forced palette`, () => {
    test.use({ colorScheme });

    test("the sign-in card and its email field each keep a visible edge", async ({ page }) => {
      await page.goto("/login");
      const card = page.locator("main > div").filter({ has: page.getByRole("heading", { name: "Sign in to dipper" }) });
      await expect(card).toHaveCount(1);
      expect(await edge(card), "the card").toBe("solid 1px");
      expect(await edge(page.getByLabel("Work email")), "the field").toBe("solid 1px");
    });

    test("the switcher keeps its edges, and the current project and area are marked in Highlight", async ({ page }) => {
      await signInWithGitHub(page, "/acme/storefront/logs");
      const mark = await highlight(page);
      const trigger = switcher(page);
      expect(await edge(trigger), "the trigger").toBe("solid 1px");

      const nav = await fills(page.getByRole("navigation").getByRole("link"));
      expect(nav.filter((link) => link.current).map((link) => link.fill), "the current area").toEqual([mark]);
      expect(nav.filter((link) => !link.current && link.fill === mark), "other areas").toEqual([]);
      const area = page.getByRole("navigation").getByRole("link", { name: "Logs" });
      const areaLabel = await measureReadability(page, area);
      expect(readable(areaLabel), `the current area's label reads on its fill: ${JSON.stringify(areaLabel)}`).toBe(true);
      const ink = await system(page, "HighlightText");

      await trigger.click();
      const panel = page.getByRole("region", { name: "Switch project" });
      await expect(panel).toBeVisible();
      expect(await edge(panel), "the panel").toBe("solid 1px");
      const projects = await fills(panel.getByRole("link"));
      expect(projects.filter((project) => project.current).map((project) => project.fill), "the current project").toEqual([mark]);
      expect(projects.filter((project) => !project.current && project.fill === mark), "other projects").toEqual([]);
      const projectLabel = await measureReadability(page, panel.getByRole("link", { name: "Storefront" }));
      expect(readable(projectLabel), `the current project's label reads on its fill: ${JSON.stringify(projectLabel)}`).toBe(true);
      const check = panel.getByRole("link", { name: "Storefront" }).locator("svg");
      await expect(check, "the current project's check").toBeVisible();
      expect(await check.evaluate((el) => getComputedStyle(el).color), "the check paints in HighlightText").toBe(ink);
    });

    test.describe("on a phone", () => {
      test.use({ viewport: { width: 390, height: 844 } });

      test("the bar and the sheet keep their edges, and the current area in the sheet is marked in Highlight", async ({ page }) => {
        await signInWithGitHub(page, "/acme/storefront/logs");
        const rule = (el: Locator, side: "Bottom" | "Left") => el.evaluate((node, side) => getComputedStyle(node)[`border${side}Style`] === "solid" && parseFloat(getComputedStyle(node)[`border${side}Width`]) > 0, side);
        expect(await rule(page.getByRole("banner"), "Bottom"), "the bar's lower edge").toBe(true);
        const sheet = await openMenu(page);
        expect(await rule(sheet, "Left"), "the sheet's inner edge").toBe(true);

        const mark = await highlight(page);
        const nav = sheet.getByRole("navigation", { name: "Project" });
        const links = await fills(nav.getByRole("link"));
        expect(links.filter((link) => link.current).map((link) => link.fill), "the current area").toEqual([mark]);
        expect(links.filter((link) => !link.current && link.fill === mark), "other areas").toEqual([]);
        const area = nav.getByRole("link", { name: "Logs" });
        const label = await measureReadability(page, area);
        expect(readable(label), `the current area's label reads on its fill: ${JSON.stringify(label)}`).toBe(true);
      });
    });

    test.describe("on the site", () => {
      test.use({ reducedMotion: "reduce" });

      test("the hero drops its gradient band, every product frame, card and dashboard tile keeps an edge, field holes keep an underline, and the header stays opaque", async ({ page }) => {
        await page.goto(`${SITE_URL}/`);
        await page.evaluate(() => document.fonts.ready);

        const band = page.locator("section:has(#hero-title) > [aria-hidden=true]");
        await expect(band, "the hero band").toHaveCount(1);
        await expect(band, "the hero band").toBeHidden();

        const frames = page.locator("[data-mock]").filter({ visible: true });
        expect(await frames.count(), "the product mocks").toBeGreaterThanOrEqual(7);
        for (const frame of await frames.all()) expect(await edge(frame), await frame.evaluate((el) => el.className)).toBe("solid 1px");

        const dashboard = frames.filter({ hasText: "Built by the dashboard agent" });
        for (const title of ["Orders", "Revenue", "p95 duration", "Revenue by hour", "Latest orders"]) {
          const tile = dashboard.locator("div", { has: page.getByText(title, { exact: true }) }).last();
          expect(await edge(tile), `the ${title} tile`).toBe("solid 1px");
        }

        const holes = page.locator("#hero-title").locator("xpath=ancestor::section").locator("span[data-f]");
        await expect(holes).toHaveCount(3);
        const underlines = await holes.evaluateAll((els) =>
          els.map((el) => {
            const style = getComputedStyle(el);
            return style.textDecorationLine.includes("underline") && style.textDecorationStyle !== "none";
          }),
        );
        expect(underlines, "each hole in the logging call").toEqual([true, true, true]);

        const header = page.locator("header").first();
        const canvas = await page.evaluate(() => {
          const probe = document.body.appendChild(document.createElement("i"));
          probe.style.backgroundColor = "Canvas";
          const color = getComputedStyle(probe).backgroundColor;
          probe.remove();
          return color;
        });
        expect(await header.evaluate((el) => getComputedStyle(el).backgroundColor), "the sticky header").toBe(canvas);
        expect(await header.evaluate((el) => `${getComputedStyle(el).borderBottomStyle} ${getComputedStyle(el).borderBottomWidth}`), "the header's rule").toBe("solid 1px");

        await page.locator("#source").scrollIntoViewIfNeeded();
        await page.screenshot({ path: `test-results/screens/${test.info().project.name}-${colorScheme}-forced-site.png` });
      });
    });
  });
}
