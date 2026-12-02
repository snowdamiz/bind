import { expect, test, type Locator, type Page } from "@playwright/test";
import { SITE_URL } from "../playwright.config.ts";
import { signInWithGitHub, switcher } from "./helpers.ts";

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
      expect(await area.evaluate((el) => getComputedStyle(el, "::before").backgroundColor), "the current area's bar").toBe(ink);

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

    test.describe("on the site", () => {
      test.use({ reducedMotion: "reduce" });

      test("a pinned field and its holes and chips are marked in Highlight, and every hole, chip, card and toggle keeps an edge", async ({ page }) => {
        await page.goto(`${SITE_URL}/`);
        await expect(page.locator("astro-island")).not.toHaveAttribute("ssr");
        const mark = await highlight(page);
        const figure = page.getByRole("figure", { name: "One logging statement, from source to dashboard" });
        const cents = figure.getByRole("button", { name: /^cents/ });
        await cents.click();
        await page.mouse.move(0, 0);
        await expect(cents).toHaveAttribute("aria-pressed", "true");

        const toggles = await figure.getByRole("button", { pressed: true }).or(figure.getByRole("button", { pressed: false })).evaluateAll((els) =>
          els.map((el) => {
            const style = getComputedStyle(el);
            return { pressed: el.getAttribute("aria-pressed") === "true", fill: style.backgroundColor, edge: `${style.borderTopStyle} ${style.borderTopWidth}`, rule: getComputedStyle(el, "::before").backgroundColor };
          }),
        );
        expect(toggles).toHaveLength(3);
        expect(toggles.filter((t) => t.pressed).map((t) => t.fill), "the pinned toggle").toEqual([mark]);
        expect(toggles.filter((t) => !t.pressed && t.fill === mark), "the other toggles").toEqual([]);
        expect(toggles.map((t) => t.edge), "every toggle's edge").toEqual(["solid 1px", "solid 1px", "solid 1px"]);
        expect(toggles.filter((t) => t.rule === "rgba(0, 0, 0, 0)"), "every toggle's rule to its hole").toEqual([]);
        const pinned = await measureReadability(page, cents);
        expect(readable(pinned), `the pinned toggle's label reads on its fill: ${JSON.stringify(pinned)}`).toBe(true);
        const inks = await cents.evaluate((el) => [getComputedStyle(el, "::before").backgroundColor, ...[...el.querySelectorAll("*")].filter((c) => c.checkVisibility()).map((c) => getComputedStyle(c).color)]);
        expect(new Set(inks), "the pinned toggle's text and rule paint in HighlightText").toEqual(new Set([await system(page, "HighlightText")]));

        const marks = await figure.locator("span[data-f]").evaluateAll((els) =>
          els.map((el) => {
            const style = getComputedStyle(el);
            const underline = style.textDecorationLine.includes("underline") && style.textDecorationStyle !== "none";
            const outline = style.outlineStyle !== "none" && parseFloat(style.outlineWidth) > 0;
            return { field: el.getAttribute("data-f"), fill: style.backgroundColor, shadow: style.boxShadow, edge: underline || outline || parseFloat(style.borderTopWidth) > 0 };
          }),
        );
        expect(marks).toHaveLength(6);
        expect(marks.filter((m) => m.fill === mark).map((m) => m.field), "the lit holes and chips").toEqual(["cents", "cents"]);
        expect(marks.filter((m) => m.fill === mark).map((m) => m.shadow), "the lit holes' and chips' accent shadows").toEqual(["none", "none"]);
        expect(marks.filter((m) => !m.edge).map((m) => m.field), "holes and chips without an edge or underline").toEqual([]);
        const chip = await measureReadability(page, figure.locator("span[data-f=cents]").nth(1));
        expect(readable(chip), `the lit chip reads on its fill: ${JSON.stringify(chip)}`).toBe(true);

        const stages = figure.getByText(/^[A-D]$/);
        await expect(stages).toHaveCount(4);
        for (const stage of await stages.all()) expect(await edge(stage), `stage ${await stage.textContent()}`).toBe("solid 1px");
        const tiles = figure.locator("div:has(> svg)");
        await expect(tiles).toHaveCount(3);
        expect(await Promise.all((await tiles.all()).map(edge)), "every tile's edge, the pinned one wider").toEqual(["solid 1px", "solid 2px", "solid 1px"]);
        expect(await figure.locator("div[data-f=cents]").evaluate((el) => getComputedStyle(el).outlineColor), "the pinned field's tile").toBe(mark);

        const plate = page.locator("p", { has: page.getByText("The GitHub install can only read.", { exact: true }) });
        const shape = page.locator("#how").getByText("One shape", { exact: true }).locator("../..");
        const report = page.locator("#drift").getByText("Drift report", { exact: false }).locator("..");
        for (const [name, card] of [["the figure", figure], ["the read-only plate", plate], ["the shape card", shape], ["the drift report", report]] as const) {
          expect(await edge(card), name).toBe("solid 1px");
        }
        await figure.screenshot({ path: `test-results/screens/${test.info().project.name}-${colorScheme}-forced-figure-pinned.png` });
      });
    });
  });
}
