import { expect, test, type Page } from "@playwright/test";
import { hero, settled } from "./helpers.ts";

type Rect = { left: number; right: number; top: number; bottom: number };
type Box = Rect & { card: { top: number; bottom: number } };
type Point = { x: number; y: number };
type Run = Rect & { text: string; hole: string | null };
type Strand = { f: string; drop: string; from: Point; to: Point; along: Point[]; width: number };

// Each drawn strand of the hero, with the field it carries, where it leaves and arrives, points along
// it and its stroke's width, in viewport pixels.
const strands = (page: Page) =>
  hero(page)
    .locator("[data-drop]")
    .evaluateAll((els) =>
      els
        .filter((el) => el.checkVisibility())
        .map((el) => {
          const line = el as SVGGeometryElement;
          const [m, length] = [line.getScreenCTM()!, line.getTotalLength()];
          const along = Array.from({ length: 65 }, (_, i) => {
            const p = line.getPointAtLength((length * i) / 64);
            const { x, y } = new DOMPoint(p.x, p.y).matrixTransform(m);
            return { x, y };
          });
          const [from, to] = [along[0]!, along.at(-1)!].sort((a, b) => a.y - b.y) as [Point, Point];
          const width = parseFloat(getComputedStyle(el).strokeWidth) * Math.hypot(m.a, m.b);
          return { f: el.closest("[data-f]")!.getAttribute("data-f")!, drop: el.getAttribute("data-drop")!, from, to, along, width };
        }),
    );

// The centre of each drawn port of the hero, with the field it marks.
const ports = (page: Page) =>
  hero(page)
    .locator("g[data-f] > circle")
    .evaluateAll((els) =>
      els
        .filter((el) => el.checkVisibility())
        .map((el) => {
          const r = el.getBoundingClientRect();
          return { f: el.closest("[data-f]")!.getAttribute("data-f")!, x: (r.left + r.right) / 2, y: (r.top + r.bottom) / 2 };
        }),
    );

// The field's hole in the code, its cell on the event card and its tile on the dashboard, each with the card around it.
const places = (page: Page, tag: "span" | "p" | "div") =>
  hero(page)
    .locator(`${tag}[data-f]`)
    .evaluateAll((els) =>
      Object.fromEntries(
        els
          .filter((el) => el.checkVisibility())
          .map((el) => {
            const r = el.getBoundingClientRect();
            const card = el.closest("[data-mock]")!.getBoundingClientRect();
            return [el.getAttribute("data-f")!, { left: r.left, right: r.right, top: r.top, bottom: r.bottom, card: { top: card.top, bottom: card.bottom } }];
          }),
      ),
    ) as Promise<Record<string, Box>>;

// Each row of each run of text in the code card, with the field whose hole holds it.
const code = (page: Page) =>
  hero(page)
    .locator("[data-mock]")
    .filter({ has: page.locator("span[data-f]") })
    .evaluate((card) => {
      const runs: Run[] = [];
      const walker = document.createTreeWalker(card, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const text = node.textContent!.trim();
        if (!text || !node.parentElement!.checkVisibility()) continue;
        const range = document.createRange();
        range.selectNodeContents(node);
        const hole = node.parentElement!.closest("[data-f]")?.getAttribute("data-f") ?? null;
        for (const r of range.getClientRects()) if (r.width > 1) runs.push({ text, hole, left: r.left, right: r.right, top: r.top, bottom: r.bottom });
      }
      return runs;
    });

// Whether the segment from a to b comes within pad of a rectangle.
function meets(a: Point, b: Point, r: Rect, pad: number) {
  const [dx, dy] = [b.x - a.x, b.y - a.y];
  let [t0, t1] = [0, 1];
  for (const [p, q] of [
    [-dx, a.x - r.left + pad],
    [dx, r.right + pad - a.x],
    [-dy, a.y - r.top + pad],
    [dy, r.bottom + pad - a.y],
  ] as const) {
    if (p === 0 && q < 0) return false;
    if (p < 0) t0 = Math.max(t0, q / p);
    if (p > 0) t1 = Math.min(t1, q / p);
  }
  return t0 <= t1;
}

const segments = (along: Point[]) => along.slice(1).map((p, i) => [along[i]!, p] as const);

const toSegment = (p: Point, a: Point, b: Point) => {
  const [dx, dy] = [b.x - a.x, b.y - a.y];
  const t = Math.max(0, Math.min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / (dx * dx + dy * dy || 1)));
  return Math.hypot(p.x - a.x - t * dx, p.y - a.y - t * dy);
};
const side = (a: Point, b: Point, p: Point) => Math.sign((b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x));

// The least distance between two strands' centre lines, 0 where they cross.
const gap = (one: Point[], other: Point[]) =>
  Math.min(
    ...segments(one).flatMap(([a, b]) =>
      segments(other).map(([c, d]) => (side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0 ? 0 : Math.min(toSegment(a, c, d), toSegment(b, c, d), toSegment(c, a, b), toSegment(d, a, b)))),
    ),
  );

function misses(strand: Strand, holes: Record<string, Box>, cells: Record<string, Box>, tiles: Record<string, Box>, text: Run[]) {
  const [start, end] = strand.drop === "into" ? [holes[strand.f], cells[strand.f]] : [cells[strand.f], tiles[strand.f]];
  const where = `${strand.drop} ${strand.f} from x ${Math.round(strand.from.x)} to x ${Math.round(strand.to.x)}`;
  if (!start || !end) return [`${where}: its ${start ? "end" : "start"} is not shown`];
  const out: string[] = [];
  if (strand.from.x < start.left || strand.from.x > start.right) out.push(`${where} leaves outside ${Math.round(start.left)}-${Math.round(start.right)}`);
  if (strand.drop === "into") {
    // An into strand leaves from just under its hole, or from the code card's edge when no code lies
    // under the hole before it, so the strand reads as leaving its own hole.
    const underHole = strand.from.y >= start.bottom - 1 && strand.from.y <= start.bottom + 6;
    const atEdge = Math.abs(strand.from.y - start.card.bottom) <= 6;
    const between = text.filter((r) => r.top >= start.bottom - 1 && r.top < strand.from.y && r.right > start.left && r.left < start.right);
    if (!underHole && !atEdge) out.push(`${where} leaves at y ${Math.round(strand.from.y)}, not just under its hole at ${Math.round(start.bottom)} or at its card's edge at ${Math.round(start.card.bottom)}`);
    else if (!underHole && between.length) out.push(`${where} leaves at its card's edge, under "${between[0]!.text}", which lies between it and its own hole`);
    // Its stroke passes no other hole and no other code.
    const through = (r: Rect) => segments(strand.along).some(([a, b]) => meets(a, b, r, strand.width / 2));
    const crossed = Object.entries(holes).filter(([f, hole]) => f !== strand.f && through(hole));
    if (crossed.length) out.push(`${where} crosses the hole of ${crossed.map(([f]) => f).join(" and ")}`);
    const over = text.filter((r) => !r.hole && through(r));
    if (over.length) out.push(`${where} runs through ${over.map((r) => `"${r.text}"`).join(", ")}`);
  } else if (Math.abs(strand.from.y - start.card.bottom) > 6) out.push(`${where} leaves at y ${Math.round(strand.from.y)}, not below its card`);
  if (strand.to.x < end.left || strand.to.x > end.right) out.push(`${where} lands outside ${Math.round(end.left)}-${Math.round(end.right)}`);
  if (Math.abs(strand.to.y - end.card.top) > 6) out.push(`${where} lands at y ${Math.round(strand.to.y)}, not on the card's top edge at ${Math.round(end.card.top)}`);
  return out;
}

test.describe("hero strands", () => {
  test.use({ reducedMotion: "reduce" });

  for (const [width, height] of [
    [1440, 900],
    [1280, 720],
    [1024, 768],
    [768, 1024],
    [740, 1024],
    [600, 960],
    [390, 844],
    [320, 568],
  ] as const) {
    test(`each field's strand leaves from under its hole in the code, passes no other code, crosses no other strand and lands above its own cell, any strand on to the dashboard lands on its tile, and ports mark their ends, at ${width}x${height}`, async ({ page }) => {
      await page.setViewportSize({ width, height });
      await page.goto("/");
      await settled(page);
      const [drawn, marked, holes, cells, tiles, text] = await Promise.all([strands(page), ports(page), places(page, "span"), places(page, "p"), places(page, "div"), code(page)]);
      expect(drawn.filter((s) => s.drop === "into").map((s) => s.f).sort(), "one strand into the event per field").toEqual(["cents", "ms", "order_id"]);
      expect(drawn.flatMap((s) => misses(s, holes, cells, tiles, text))).toEqual([]);
      const touching = drawn.flatMap((one, i) =>
        drawn
          .slice(i + 1)
          .filter((other) => other.drop === one.drop && gap(one.along, other.along) < (one.width + other.width) / 2)
          .map((other) => `${one.drop} ${one.f} and ${other.f}`),
      );
      expect(touching, "strands of one drop whose strokes cross or touch").toEqual([]);
      // A strand into the event has a port where it lands; one on to the dashboard has one at each end.
      const ends = drawn.flatMap((s) => (s.drop === "into" ? [s.to] : [s.from, s.to]).map((p) => ({ f: s.f, ...p })));
      const unmatched = (of: typeof ends, among: typeof ends) => of.filter((p) => !among.some((q) => q.f === p.f && Math.hypot(q.x - p.x, q.y - p.y) <= 1)).map((p) => `${p.f} at ${Math.round(p.x)},${Math.round(p.y)}`);
      expect(unmatched(ends, marked), "strand ends without a port").toEqual([]);
      expect(unmatched(marked, ends), "ports at no strand's end").toEqual([]);
    });
  }

  // Each strand's sideways run for every pixel it drops, by field.
  const slopes = async (page: Page, width: number) => {
    await page.setViewportSize({ width, height: 900 });
    await page.goto("/");
    await settled(page);
    return Object.fromEntries((await strands(page)).filter((s) => s.drop === "into").map((s) => [s.f, Math.abs(s.to.x - s.from.x) / (s.to.y - s.from.y)]));
  };

  test("on a wider phone each strand into the event runs no further sideways for its drop than on a 390px phone", async ({ page }) => {
    const phone = await slopes(page, 390);
    for (const width of [480, 600, 740, 767]) {
      const wider = await slopes(page, width);
      for (const [f, slope] of Object.entries(wider)) expect(slope, `${f}'s slope at ${width}px against ${phone[f]!.toFixed(2)} at 390px`).toBeLessThanOrEqual(phone[f]! + 0.05);
    }
  });
});

for (const [width, height] of [
  [1440, 900],
  [1280, 720],
  [1024, 768],
] as const) {
  test(`hovering a field's tile lights its strands and dims the other two, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    await hero(page).locator("div[data-f=cents]").hover();
    await expect
      .poll(() =>
        hero(page)
          .locator("[data-drop]")
          .evaluateAll((els) => {
            const seen = new Map<string, Set<string>>();
            for (const el of els) {
              if (!el.checkVisibility()) continue;
              const f = el.closest("[data-f]")!.getAttribute("data-f")!;
              seen.set(f, (seen.get(f) ?? new Set()).add(getComputedStyle(el).opacity));
            }
            return [...seen].map(([f, opacity]) => `${f} ${[...opacity].join(" ")}`).sort();
          }),
      )
      .toEqual(["cents 1", "ms 0.25", "order_id 0.25"]);
  });
}
