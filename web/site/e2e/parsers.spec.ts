import { expect, test } from "@playwright/test";
import { settled } from "./helpers.ts";

// Level cells end their content 16px apart: the spec figure stops 8px above its cell's edge and a caption
// 24px above its own. Inside a cell, the terminal's last line sits its own padding above the terminal's edge.
// So a gap past 24px is ground that the content leaves empty.
const LEVEL = 24;

for (const [width, height] of [
  [1440, 900],
  [1280, 720],
  [1024, 768],
] as const) {
  test(`the Parsers section's two columns end level, and the terminal's text runs to the end of its cell, at ${width}x${height}`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto("/");
    await settled(page);
    const { left, right, belowTerminal } = await page.locator("#keep").evaluate((section) => {
      const head = section.querySelector("h2")!.parentElement!;
      const box = section.getBoundingClientRect();
      const middle = box.left + box.width / 2;
      const parts = [...section.querySelectorAll("[data-mock], h3, p")].filter((el) => !head.contains(el) && el.checkVisibility()).map((el) => el.getBoundingClientRect());
      const end = (left: boolean) => Math.max(...parts.filter((r) => (r.left + r.right) / 2 < middle === left).map((r) => r.bottom));
      const terminal = [...section.querySelectorAll("pre")].find((pre) => pre.textContent!.includes("dipper pull"))!;
      const text = document.createRange();
      text.selectNodeContents(terminal);
      const lastLine = Math.max(...[...text.getClientRects()].map((r) => r.bottom));
      const cell = terminal.closest("[data-mock]")!.parentElement!;
      const cellEnd = cell.getBoundingClientRect().bottom - parseFloat(getComputedStyle(cell).paddingBottom);
      return { left: end(true), right: end(false), belowTerminal: cellEnd - lastLine };
    });
    expect(Math.abs(left - right), `the left column ends at ${left}, the right at ${right}`).toBeLessThanOrEqual(LEVEL);
    expect(belowTerminal, "empty ground under the terminal's last line, in it or below it").toBeLessThanOrEqual(LEVEL);
  });
}
