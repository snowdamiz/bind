import { expect, test, type Page } from "@playwright/test";
import { hero, settled } from "./helpers.ts";

const mock = (page: Page, has: string) => hero(page).locator("[data-mock]").filter({ has: page.locator(has) });
const dashboard = (page: Page) => mock(page, "div[data-f]");

// The mean brightness of each pixel row in a strip of the screen, top to bottom, from 0 to 255.
async function rowBrightness(page: Page, clip: { x: number; y: number; width: number; height: number }) {
  const shot = await page.screenshot({ clip, scale: "css", animations: "disabled" });
  return page.evaluate(async (src) => {
    const img = new Image();
    img.src = `data:image/png;base64,${src}`;
    await img.decode();
    const canvas = document.createElement("canvas");
    [canvas.width, canvas.height] = [img.width, img.height];
    const context = canvas.getContext("2d")!;
    context.drawImage(img, 0, 0);
    const { data } = context.getImageData(0, 0, img.width, img.height);
    return Array.from({ length: img.height }, (_, row) => {
      let sum = 0;
      for (let i = row * img.width * 4; i < (row + 1) * img.width * 4; i += 4) sum += (data[i]! + data[i + 1]! + data[i + 2]!) / 3;
      return sum / img.width;
    });
  }, shot.toString("base64"));
}

test.describe("hero", () => {
  test.use({ reducedMotion: "reduce" });

  // At 83rem and up the band ends at the hero's edge, and that edge is meant to show.
  for (const colorScheme of ["light", "dark"] as const) {
    for (const [width, height] of [
      [1280, 720],
      [1024, 768],
      [768, 1024],
      [390, 844],
    ] as const) {
      test(`the dashboard's shadow fades out over the next section rather than stopping in a line at the hero's edge, at ${width}x${height} in ${colorScheme}`, async ({ page }) => {
        await page.emulateMedia({ colorScheme });
        await page.setViewportSize({ width, height });
        await page.goto("/");
        await settled(page);
        await hero(page).evaluate((el) => window.scrollBy(0, el.getBoundingClientRect().bottom - innerHeight / 2));
        const edge = Math.round(await hero(page).evaluate((el) => el.getBoundingClientRect().bottom));
        const frame = (await dashboard(page).boundingBox())!;
        expect(edge - (frame.y + frame.height), "the shadow reaches the hero's edge").toBeLessThan(120);
        const rows = await rowBrightness(page, { x: frame.x + frame.width * 0.3, y: edge - 3, width: frame.width * 0.4, height: 6 });
        // A smooth fade still steps by up to one level of 8-bit color from row to row; the cut stepped by 2 to 14.
        expect(Math.abs(rows[3]! - rows[2]!), "the brightness step across the hero's edge").toBeLessThanOrEqual(1.5);
      });
    }
  }

  for (const [width, height] of [
    [1440, 900],
    [1280, 720],
    [1024, 768],
    [768, 1024],
    [390, 844],
    [320, 568],
  ] as const) {
    test(`the event card's cells sit on the card's surface, with a divider between neighbours in the order they show, at ${width}x${height}`, async ({ page }) => {
      await page.setViewportSize({ width, height });
      await page.goto("/");
      await settled(page);
      const cells = await hero(page)
        .locator("p[data-f]")
        .evaluateAll((els) =>
          els
            .filter((el) => el.checkVisibility())
            .map((el) => ({ left: el.getBoundingClientRect().left, background: getComputedStyle(el).backgroundColor, divider: parseFloat(getComputedStyle(el).borderLeftWidth) }))
            .sort((a, b) => a.left - b.left),
        );
      expect(cells.map((c) => c.background)).toEqual(Array(3).fill("rgba(0, 0, 0, 0)"));
      expect(cells.map((c) => c.divider)).toEqual([0, 1, 1]);
    });
  }

  for (const [width, height] of [
    [1920, 1080],
    [1600, 900],
    [1440, 900],
    [1280, 720],
    [1024, 768],
  ] as const) {
    test(`the hero leaves room under the header and above the dashboard, at ${width}x${height}`, async ({ page }) => {
      await page.setViewportSize({ width, height });
      await page.goto("/");
      await settled(page);
      const box = async (has: Promise<{ y: number; height: number } | null>) => (await has)!;
      const [header, title, code, event, plate, frame] = await Promise.all([
        box(page.getByRole("banner").boundingBox()),
        box(hero(page).getByRole("heading", { level: 1 }).boundingBox()),
        box(mock(page, "span[data-f]").boundingBox()),
        box(mock(page, "p[data-f]").boundingBox()),
        box(hero(page).locator("[data-mock]").filter({ hasText: "dipper GitHub App" }).boundingBox()),
        box(dashboard(page).boundingBox()),
      ]);
      expect(Math.min(title.y, code.y) - (header.y + header.height), "space under the header").toBeGreaterThanOrEqual(56);
      expect(frame.y - (plate.y + plate.height), "space between the GitHub App plate and the dashboard").toBeGreaterThanOrEqual(48);
      expect(frame.y - (event.y + event.height), "space between the event card and the dashboard").toBeGreaterThanOrEqual(48);
    });
  }
});
