import type { Page } from "@playwright/test";

export const PHONE = { width: 390, height: 844 };

export const hero = (page: Page) => page.locator("main > section").first();

// Scroll-linked animations never finish on their own, so only the document-timeline ones have to settle.
export async function settled(page: Page) {
  await page.evaluate(() => document.fonts.ready);
  await page.waitForFunction(() => document.getAnimations().every((a) => a.timeline !== document.timeline || a.playState === "finished"));
}

// Every script the page requests, by path.
export function scriptRequests(page: Page) {
  const paths: string[] = [];
  page.on("request", (request) => {
    const path = new URL(request.url()).pathname;
    if (request.resourceType() === "script" || /\.m?js$/.test(path)) paths.push(path);
  });
  return paths;
}

// Visits every part of the page, so lazy work has its chance to run and request scripts.
export async function scrollThrough(page: Page) {
  const total = await page.evaluate(() => document.documentElement.scrollHeight);
  for (let y = 0; y < total; y += 600) await page.evaluate((top) => window.scrollTo(0, top), y);
  await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
}
