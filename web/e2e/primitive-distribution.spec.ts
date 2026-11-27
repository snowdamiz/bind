import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let origin: string;

test.beforeAll(async () => {
  server = await createServer({ server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing fixture server port");
  origin = `http://127.0.0.1:${address.port}`;
});
test.afterAll(async () => { await server?.close(); });

for (const colorScheme of ["light", "dark"] as const) {
  test(`distribution states in ${colorScheme}`, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(`${origin}/fixture/primitives/distribution/index.html`);
    for (const state of ["ready", "loading", "empty", "error", "partial", "stale"]) {
      const card = page.getByRole("region", { name: `Request latency · ${state}` });
      await expect(card).toBeVisible();
      if (state === "ready" || state === "partial" || state === "stale") {
        await expect(card.getByText("390 observations")).toBeVisible();
        await expect(card.getByText("470 ms")).toBeVisible();
        const chart = card.getByRole("img", { name: "Latency histogram" });
        await expect(chart).toHaveAccessibleDescription(/200 ms – 300 ms: 156 observations/);
        await expect(chart.locator("svg")).toBeVisible();
        await expect(chart.getByText("150", { exact: true })).toBeVisible();
      } else {
        await expect(card.getByRole("img")).toHaveCount(0);
      }
      if (state === "loading") await expect(card).toHaveAttribute("aria-busy", "true");
      if (state === "empty") await expect(card.getByRole("status")).toContainText("production");
      if (state === "error") await expect(card.getByRole("alert")).toContainText("timed out");
      if (state === "partial") await expect(card.getByRole("status")).toContainText("One service");
      if (state === "stale") await expect(card.getByRole("status")).toContainText("14:32 UTC");
      if (process.platform === "darwin") {
        await expect(card).toHaveScreenshot(`distribution-${state}-${colorScheme}.png`);
      } else {
        await testInfo.attach(`distribution-${state}-${colorScheme}`, { body: await card.screenshot(), contentType: "image/png" });
      }
    }
  });
}
