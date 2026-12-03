import { expect, test, type Page } from "@playwright/test";
import { hero, settled } from "./helpers.ts";

// Text another element paints over, text its own box cuts off, and text that spills out of the box
// that lays it out, such as a label wrapping out of a fixed-height button. A box may cut text on
// purpose only behind an ellipsis or a fade (a mask), so those cuts pass.
async function hiddenText(page: Page) {
  const hidden = new Set<string>();
  const { height } = page.viewportSize()!;
  const total = await page.evaluate(() => document.documentElement.scrollHeight);
  for (let y = 0; y < total; y += Math.round(height / 2)) {
    await page.evaluate((top) => window.scrollTo(0, top), y);
    const found = await page.evaluate(() => {
      const header = document.querySelector("body > header")!.getBoundingClientRect().bottom;
      const out: string[] = [];
      const walker = document.createTreeWalker(document.querySelector("main")!, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const el = node.parentElement!;
        const text = node.textContent!.trim();
        if (!text || el.closest(".sr-only") || !el.checkVisibility({ visibilityProperty: true, opacityProperty: true })) continue;
        const section = el.closest("section");
        const where = `"${text.slice(0, 40)}" in ${section?.id ? `#${section.id}` : `the section labelled by #${section?.getAttribute("aria-labelledby")}`}`;
        let view = { left: -Infinity, right: Infinity, top: header, bottom: innerHeight };
        const boxes: { box: typeof view; meant: boolean; tag: string }[] = [];
        let meant = false;
        for (let a: Element | null = el; a; a = a.parentElement) {
          const style = getComputedStyle(a);
          meant ||= style.textOverflow === "ellipsis" || (style.maskImage ?? "none") !== "none" || (style.webkitMaskImage ?? "none") !== "none";
          if (style.overflowX === "visible" && style.overflowY === "visible") continue;
          const r = a.getBoundingClientRect();
          // Overflow cuts at the padding box.
          const box = { left: r.left + a.clientLeft, top: r.top + a.clientTop, right: r.left + a.clientLeft + a.clientWidth, bottom: r.top + a.clientTop + a.clientHeight };
          boxes.push({ box, meant, tag: a.tagName.toLowerCase() });
          view = { left: Math.max(view.left, box.left), right: Math.min(view.right, box.right), top: Math.max(view.top, box.top), bottom: Math.min(view.bottom, box.bottom) };
        }
        // The box that lays the text out: the nearest ancestor that is not an inline.
        let layout: Element = el;
        while (getComputedStyle(layout).display.startsWith("inline") && !getComputedStyle(layout).display.startsWith("inline-") && layout.parentElement) layout = layout.parentElement;
        const layoutStyle = getComputedStyle(layout);
        // A box that clips its overflow is checked as a cut below, not as a spill.
        const own = layoutStyle.overflowX === "visible" && layoutStyle.overflowY === "visible" ? layout.getBoundingClientRect() : null;
        const range = document.createRange();
        range.selectNodeContents(node);
        for (const r of range.getClientRects()) {
          if (r.width < 1) continue;
          // A glyph run's box is its font's full height, taller than its line when the line height is
          // tight, so a line may overhang its box by that much without losing any of its letters.
          const lineHeight = parseFloat(getComputedStyle(el).lineHeight) || r.height;
          const slack = Math.max(1, (r.height - Math.min(lineHeight, parseFloat(getComputedStyle(el).fontSize))) / 2 + 1);
          if (own && (r.left < own.left - 1 || r.right > own.right + 1 || r.top < own.top - slack || r.bottom > own.bottom + slack)) out.push(`${where} spills out of its <${layout.tagName.toLowerCase()}>`);
          for (const { box, meant: allowed, tag } of boxes) {
            if (allowed) continue;
            const cut = r.left < box.left - 1 || r.right > box.right + 1 || r.top < box.top - slack || r.bottom > box.bottom + slack;
            if (cut) out.push(`${where} cut off by its <${tag}>`);
          }
          // A line is tested at its own middle, from a scroll step that shows it; the steps are half a
          // view apart, so one does. Nearer its edge, the point can fall where the glyph box of a
          // tightly set line above overhangs it, with no letters there.
          const middle = (r.top + r.bottom) / 2;
          const left = Math.max(r.left, view.left);
          const right = Math.min(r.right, view.right);
          if (right - left < 2 || middle < view.top || middle > view.bottom) continue;
          const hit = [0.1, 0.5, 0.9].map((f) => document.elementFromPoint(left + (right - left) * f, middle)).find((h) => h && !el.contains(h) && !h.contains(el));
          if (hit) out.push(`${where} under <${hit.tagName.toLowerCase()}>`);
        }
      }
      return out;
    });
    for (const f of found) hidden.add(f);
  }
  return [...hidden];
}

// Monospace text that sets on more rows than the lines its own text breaks into, such as a log line,
// a template, code or a terminal line that wraps. Text nodes count together up to the outermost
// monospace element that holds them inline, so a line split across spans still counts as one line,
// while each <code> in a paragraph of prose counts on its own.
async function wrappedMonospace(page: Page) {
  return page.locator("main").evaluate((main) => {
    const mono = (el: Element) => /mono/i.test(getComputedStyle(el).fontFamily.split(",")[0]!);
    const boxes = new Map<Element, DOMRect[]>();
    const walker = document.createTreeWalker(main, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const el = node.parentElement!;
      if (!node.textContent!.trim() || el.closest(".sr-only") || !el.checkVisibility()) continue;
      if (!mono(el)) continue;
      let box: Element = el;
      while (getComputedStyle(box).display === "inline" && box.parentElement && mono(box.parentElement)) box = box.parentElement;
      const range = document.createRange();
      range.selectNodeContents(node);
      boxes.set(box, [...(boxes.get(box) ?? []), ...[...range.getClientRects()].filter((r) => r.width > 1)]);
    }
    return [...boxes].flatMap(([box, rects]) => {
      const rows = rects.sort((a, b) => a.top - b.top).reduce<DOMRect[]>((found, r) => (found.length && r.top < found.at(-1)!.bottom - 2 ? found : [...found, r]), []).length;
      const lines = (box as HTMLElement).innerText.trim().split("\n").length;
      const section = box.closest("section");
      const where = section?.id ? `#${section.id}` : `the section labelled by #${section?.getAttribute("aria-labelledby")}`;
      return rows > lines ? [`"${(box.textContent ?? "").trim().slice(0, 40)}" in ${where} sets on ${rows} rows for ${lines} lines`] : [];
    });
  });
}

test("the monospace check counts each run of monospace in prose on its own", async ({ page }) => {
  await page.setContent(`
    <main>
      <section aria-labelledby="fixture-title">
        <h2 id="fixture-title">Fixture</h2>
        <p style="width: 14ch; font: 16px/1.5 sans-serif"><code style="font-family: monospace">one</code> and words to wrap onto rows <code style="font-family: monospace">two</code></p>
        <p style="width: 14ch; font: 16px/1.5 sans-serif">first<br /><code style="font-family: monospace">a_long_name another_name</code></p>
      </section>
    </main>
  `);
  expect(await wrappedMonospace(page)).toEqual(['"a_long_name another_name" in the section labelled by #fixture-title sets on 2 rows for 1 lines']);
});

test.describe("monospace on a phone", () => {
  test.use({ reducedMotion: "reduce" });

  for (const [width, height] of [
    [767, 1024],
    [600, 960],
    [390, 844],
    [360, 640],
    [320, 568],
  ] as const) {
    test(`no log line, template, code or terminal line wraps onto a second row, at ${width}x${height}`, async ({ page }) => {
      await page.setViewportSize({ width, height });
      await page.goto("/");
      await settled(page);
      expect(await wrappedMonospace(page)).toEqual([]);
    });
  }
});

test.describe("overlap and clipping", () => {
  test.use({ reducedMotion: "reduce" });

  for (const colorScheme of ["light", "dark"] as const) {
    for (const [width, height] of [
      [1440, 900],
      [1024, 768],
      [768, 1024],
      [767, 1024],
      [600, 960],
      [390, 844],
      [360, 640],
      [320, 568],
    ] as const) {
      test(`no text is covered by a neighbour or cut off by its own box, at ${width}x${height} in ${colorScheme}`, async ({ page }) => {
        await page.emulateMedia({ colorScheme });
        await page.setViewportSize({ width, height });
        await page.goto("/");
        await settled(page);
        expect(await hiddenText(page)).toEqual([]);
      });
    }
  }
});

for (const [width, height] of [
  [1440, 900],
  [1280, 720],
  [1024, 768],
  [768, 1024],
  [390, 844],
] as const) {
  test(`the hero's copy and event card keep clear of the dashboard under them, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const mock = (has: string) => hero(page).locator("[data-mock]").filter({ has: page.locator(has) });
    const [plate, event, frame] = await Promise.all([hero(page).locator("[data-mock]").filter({ hasText: "dipper GitHub App" }).boundingBox(), mock("p[data-f]").boundingBox(), mock("div[data-f]").boundingBox()]);
    expect(frame!.y - (plate!.y + plate!.height), "space between the GitHub App plate and the dashboard").toBeGreaterThanOrEqual(24);
    expect(frame!.y - (event!.y + event!.height), "space between the event card and the dashboard").toBeGreaterThanOrEqual(24);
  });
}
