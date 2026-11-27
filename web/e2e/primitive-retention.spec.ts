import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let fixtureUrl: string;

test.beforeAll(async () => {
  server = await createServer({ mode: "fixture", server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing fixture server address");
  fixtureUrl = `http://127.0.0.1:${address.port}/fixture/primitives/retention/index.html`;
});
test.afterAll(async () => { await server?.close(); });

for (const colorScheme of ["light", "dark"] as const) {
  test(`retention states in ${colorScheme}`, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(fixtureUrl);
    const ready = page.getByRole("region", { name: "Weekly retention · ready" });
    await expect(ready.getByRole("columnheader", { name: "week 4" })).toBeVisible();
    await expect(ready.getByRole("rowheader", { name: "Nov 2", exact: true })).toBeVisible();
    await expect(ready.getByRole("cell", { name: "0%", exact: true })).toBeVisible();
    await expect(ready.getByRole("cell", { name: "Not available" })).toHaveCount(7);
    await page.keyboard.press("Tab");
    await expect(ready.getByRole("region", { name: "Retention cohort grid" })).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(page.getByRole("region", { name: "Weekly retention · loading" })).toHaveAttribute("aria-busy", "true");
    await expect(page.getByText("No cohorts match environment = staging.")).toBeVisible();
    await expect(page.getByRole("alert")).toContainText("timed out");
    await expect(page.getByText("Partial data · Recent cohorts are still being indexed.")).toBeVisible();
    await expect(page.getByText("Stale data · Last fetched Nov 26, 14:30 UTC")).toBeVisible();
    await page.locator("body").click({ position: { x: 8, y: 8 } });
    for (const state of ["ready", "loading", "empty", "error", "partial", "stale"]) {
      const panel = page.getByRole("region", { name: `Weekly retention · ${state}` });
      if (process.platform === "darwin") {
        await expect(panel).toHaveScreenshot(`retention-${state}-${colorScheme}.png`);
      } else {
        await testInfo.attach(`retention-${state}-${colorScheme}`, { body: await panel.screenshot(), contentType: "image/png" });
      }
    }
  });
}
