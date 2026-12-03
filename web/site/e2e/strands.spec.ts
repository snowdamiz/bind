import { expect, test, type Page } from "@playwright/test";
import { hero, settled } from "./helpers.ts";

type Box = { left: number; right: number; top: number; bottom: number; card: { top: number; bottom: number } };
type Strand = { f: string; drop: string; from: { x: number; y: number }; to: { x: number; y: number } };

// Each drawn strand of the hero, with the field it carries and where it leaves and arrives, in viewport pixels.
const strands = (page: Page) =>
  hero(page)
    .locator("[data-drop]")
    .evaluateAll((els) =>
      els
        .filter((el) => el.checkVisibility())
        .map((el) => {
          let ends: { x: number; y: number }[];
          if (el instanceof SVGGeometryElement) {
            const m = el.getScreenCTM()!;
            ends = [0, el.getTotalLength()].map((at) => {
              const p = el.getPointAtLength(at);
              return new DOMPoint(p.x, p.y).matrixTransform(m);
            });
          } else {
            const r = el.getBoundingClientRect();
            ends = [
              { x: r.left + r.width / 2, y: r.top },
              { x: r.left + r.width / 2, y: r.bottom },
            ];
          }
          const [from, to] = ends.sort((a, b) => a.y - b.y) as [DOMPoint, DOMPoint];
          return { f: el.closest("[data-f]")!.getAttribute("data-f")!, drop: el.getAttribute("data-drop")!, from: { x: from.x, y: from.y }, to: { x: to.x, y: to.y } };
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

function misses(strand: Strand, holes: Record<string, Box>, cells: Record<string, Box>, tiles: Record<string, Box>) {
  const [start, end] = strand.drop === "into" ? [holes[strand.f], cells[strand.f]] : [cells[strand.f], tiles[strand.f]];
  const where = `${strand.drop} ${strand.f} from x ${Math.round(strand.from.x)} to x ${Math.round(strand.to.x)}`;
  if (!start || !end) return [`${where}: its ${start ? "end" : "start"} is not shown`];
  const out: string[] = [];
  if (strand.from.x < start.left || strand.from.x > start.right) out.push(`${where} leaves outside ${Math.round(start.left)}-${Math.round(start.right)}`);
  if (strand.drop === "into") {
    // An into strand leaves from under its hole, no lower than the code card's edge, and no other hole
    // lies between the two, so the strand reads as leaving its own hole.
    if (strand.from.y < start.bottom - 1 || strand.from.y > Math.max(start.bottom, start.card.bottom) + 6) out.push(`${where} leaves at y ${Math.round(strand.from.y)}, not between its hole at ${Math.round(start.bottom)} and its card's edge at ${Math.round(start.card.bottom)}`);
    const passed = Object.entries(holes).filter(([f, hole]) => f !== strand.f && hole.left <= strand.from.x && strand.from.x <= hole.right && hole.bottom > start.bottom && hole.top < strand.from.y);
    if (passed.length) out.push(`${where} leaves from under ${passed.map(([f]) => f).join(" and ")}, between it and its own hole`);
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
    test(`each field's strand leaves from under its hole in the code and lands above its own cell, and any strand on to the dashboard lands on its tile, at ${width}x${height}`, async ({ page }) => {
      await page.setViewportSize({ width, height });
      await page.goto("/");
      await settled(page);
      const [drawn, holes, cells, tiles] = await Promise.all([strands(page), places(page, "span"), places(page, "p"), places(page, "div")]);
      expect(drawn.filter((s) => s.drop === "into").map((s) => s.f).sort(), "one strand into the event per field").toEqual(["cents", "ms", "order_id"]);
      expect(drawn.flatMap((s) => misses(s, holes, cells, tiles))).toEqual([]);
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
