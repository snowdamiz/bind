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
      // A glyph run's box is its font's full height, taller than its line when the line height is
      // tight, so a line may overhang its box by that much without losing any of its letters.
      const slack = (of: Element, r: DOMRect) => {
        const style = getComputedStyle(of);
        const lineHeight = parseFloat(style.lineHeight) || r.height;
        return Math.max(1, (r.height - Math.min(lineHeight, parseFloat(style.fontSize))) / 2 + 1);
      };
      const inside = (x: number, y: number, b: { left: number; right: number; top: number; bottom: number }) => x >= b.left && x <= b.right && y >= b.top && y <= b.bottom;
      // elementFromPoint hits an element wherever its glyph boxes reach, so a hit outside the element's
      // own box does not count where only a glyph box's empty overhang lies. Any other hit counts: a
      // ::before or ::after can paint outside its host's box, and a line's stroke outside the line's.
      const covers = (hit: Element, x: number, y: number) => {
        // This passes a tight number's overhang only if the number is a block: an inline's own box is its glyph box.
        if (inside(x, y, hit.getBoundingClientRect())) return true;
        const glyphs = [...hit.childNodes]
          .filter((child) => child.nodeType === Node.TEXT_NODE && child.textContent!.trim())
          .flatMap((child) => {
            const range = document.createRange();
            range.selectNodeContents(child);
            return [...range.getClientRects()];
          });
        const on = (by: (q: DOMRect) => number) => glyphs.some((q) => inside(x, y, { left: q.left - 1, right: q.right + 1, top: q.top + by(q), bottom: q.bottom - by(q) }));
        return !on(() => -1) || on((q) => slack(hit, q));
      };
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
          const s = slack(el, r);
          if (own && (r.left < own.left - 1 || r.right > own.right + 1 || r.top < own.top - s || r.bottom > own.bottom + s)) out.push(`${where} spills out of its <${layout.tagName.toLowerCase()}>`);
          for (const { box, meant: allowed, tag } of boxes) {
            if (allowed) continue;
            const cut = r.left < box.left - 1 || r.right > box.right + 1 || r.top < box.top - s || r.bottom > box.bottom + s;
            if (cut) out.push(`${where} cut off by its <${tag}>`);
          }
          // The line's letters lie between its top and bottom slack. A point the view does not show is
          // left to the scroll step that shows it; the steps are half a view apart, so one does.
          const left = Math.max(r.left, view.left);
          const right = Math.min(r.right, view.right);
          if (right - left < 2) continue;
          const points = [r.top + s, (r.top + r.bottom) / 2, r.bottom - s]
            .filter((y) => y >= view.top && y <= view.bottom)
            .flatMap((y) => [0.1, 0.5, 0.9].map((f) => ({ x: left + (right - left) * f, y })));
          const hit = points.map(({ x, y }) => ({ x, y, h: document.elementFromPoint(x, y) })).find(({ x, y, h }) => h && !el.contains(h) && !h.contains(el) && covers(h, x, y));
          if (hit) out.push(`${where} under <${hit.h!.tagName.toLowerCase()}>`);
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

test("the cover check finds a card, a pseudo-element or a stroke over any part of a line's letters, and passes a tight number whose glyph box overhangs the label under it, with or without an empty ::after", async ({ page }) => {
  const card = (place: string) => `<div style="position: absolute; left: 0; right: 0; ${place}; background: white"></div>`;
  await page.setContent(`
    <style>
      .card-after { position: relative; height: 8px }
      .card-after::after { content: ""; position: absolute; left: 0; right: 0; top: 100%; height: 24px; background: white }
      .empty-after::after { content: "" }
    </style>
    <header></header>
    <main>
      <section aria-labelledby="fixture-title">
        <h2 id="fixture-title">Fixture</h2>
        <div style="width: 300px; font: 16px/24px Arial, sans-serif">
          <div style="position: relative"><p style="margin: 0">Covered over its top</p>${card("top: 0; height: 40%")}</div>
          <div style="position: relative"><p style="margin: 0">Covered over its bottom</p>${card("bottom: 0; height: 40%")}</div>
          <div style="position: relative"><p style="margin: 0">Covered over its middle</p>${card("top: 40%; height: 20%")}</div>
          <div class="card-after"></div>
          <p style="margin: 0">Covered by the ::after of an empty box</p>
          <p class="card-after" style="margin: 0; font-size: 6px; line-height: 8px">Label</p>
          <p style="margin: 0">Covered by the ::after of a label</p>
          <div style="position: relative">
            <p style="margin: 0">Covered by a stroke</p>
            <svg style="position: absolute; inset: 0; width: 100%; height: 100%"><line x1="0" y1="12" x2="300" y2="12" stroke="white" stroke-width="20" /></svg>
          </div>
          <div style="display: grid; font: 14px/1.35 Arial, sans-serif">
            <span style="grid-row: 2">Event types with a parser</span>
            <b style="grid-row: 1; font: 500 52px/0.9 Arial, sans-serif">236</b>
          </div>
          <div style="display: grid; font: 14px/1.35 Arial, sans-serif">
            <span style="grid-row: 2">Events this month</span>
            <b class="empty-after" style="grid-row: 1; font: 500 52px/0.9 Arial, sans-serif">236</b>
          </div>
        </div>
      </section>
    </main>
  `);
  expect(await hiddenText(page)).toEqual([
    '"Covered over its top" in the section labelled by #fixture-title under <div>',
    '"Covered over its bottom" in the section labelled by #fixture-title under <div>',
    '"Covered over its middle" in the section labelled by #fixture-title under <div>',
    '"Covered by the ::after of an empty box" in the section labelled by #fixture-title under <div>',
    '"Covered by the ::after of a label" in the section labelled by #fixture-title under <p>',
    '"Covered by a stroke" in the section labelled by #fixture-title under <line>',
  ]);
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
