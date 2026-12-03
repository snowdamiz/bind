import { expect, test, type Page } from "@playwright/test";
import { hero, settled } from "./helpers.ts";

// The share of pixels in the strip just above the dashboard's frame that change when the band is hidden.
async function bandAboveFrame(page: Page) {
  const band = page.locator("section:has(#hero-title) > [aria-hidden=true]");
  const frame = hero(page).locator("[data-mock]").filter({ has: page.locator("div[data-f]") });
  await frame.evaluate((el) => window.scrollBy(0, el.getBoundingClientRect().top - innerHeight / 2));
  const top = (await frame.boundingBox())!.y;
  const clip = { x: 0, y: top - 40, width: page.viewportSize()!.width, height: 36 };
  const shown = await page.screenshot({ clip, animations: "disabled" });
  await band.evaluate((el: HTMLElement) => (el.style.visibility = "hidden"));
  const hidden = await page.screenshot({ clip, animations: "disabled" });
  return page.evaluate(
    async ([a, b]) => {
      const pixels = async (src: string) => {
        const img = new Image();
        img.src = `data:image/png;base64,${src}`;
        await img.decode();
        const canvas = document.createElement("canvas");
        [canvas.width, canvas.height] = [img.width, img.height];
        const context = canvas.getContext("2d")!;
        context.drawImage(img, 0, 0);
        return context.getImageData(0, 0, img.width, img.height).data;
      };
      const [x, y] = await Promise.all([pixels(a!), pixels(b!)]);
      let differ = 0;
      for (let i = 0; i < x.length; i += 4) if (Math.abs(x[i]! - y[i]!) + Math.abs(x[i + 1]! - y[i + 1]!) + Math.abs(x[i + 2]! - y[i + 2]!) > 48) differ++;
      return differ / (x.length / 4);
    },
    [shown.toString("base64"), hidden.toString("base64")],
  );
}

test.describe("hero band", () => {
  test.use({ reducedMotion: "reduce" });

  for (const colorScheme of ["light", "dark"] as const) {
    for (const [width, height] of [
      [1440, 900],
      [1328, 800],
      [1327, 800],
      [1280, 720],
      [1024, 768],
      [768, 1024],
      [390, 844],
    ] as const) {
      test(`the band shows only where it crosses above the dashboard, not as a sliver past its edges, at ${width}x${height} in ${colorScheme}`, async ({ page }) => {
        await page.emulateMedia({ colorScheme });
        await page.setViewportSize({ width, height });
        await page.goto("/");
        await settled(page);
        const band = page.locator("section:has(#hero-title) > [aria-hidden=true]");
        await expect(band).toHaveCount(1);
        // The wide layout leaves room above the dashboard for the band, and keeps it.
        if (width >= 1328) await expect(band).toBeVisible();
        if (await band.isVisible()) expect(await bandAboveFrame(page), "the band's share of the strip above the dashboard").toBeGreaterThan(0.1);
      });
    }
  }
});
