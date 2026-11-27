import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let url: string;
test.beforeAll(async () => {
  // The shared fixture build lists entries explicitly. Serve this isolated story
  // through Vite until the primitive entries are integrated by the coordinator.
  server = await createServer({ mode: "fixture", server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("No fixture server address");
  url = `http://127.0.0.1:${address.port}/fixture/primitives/heatmap/index.html`;
});
test.afterAll(async () => { await server?.close(); });

for (const colorScheme of ["light", "dark"] as const) {
  test(`heatmap states in ${colorScheme}`, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    for (const state of ["loading", "empty", "error", "partial", "stale", "ready", "log", "invalid"]) {
      await page.goto(`${url}?state=${state}`);
      const card = page.getByRole("region", { name: "Requests by hour" });
      const chart = card.getByRole("img", { name: "Requests by hour heatmap" });
      if (["partial", "stale", "ready", "log"].includes(state)) {
        await expect(chart.locator("svg")).toBeVisible();
        await expect(chart).toHaveAccessibleDescription(/measured cells, .* missing/);
      } else {
        await expect(chart).toHaveCount(0);
      }
      if (state === "loading") await expect(card).toHaveAttribute("aria-busy", "true");
      if (state === "empty") await expect(card.getByRole("status")).toContainText("environment = staging");
      if (state === "error") await expect(card.getByRole("alert")).toContainText("timed out");
      if (state === "partial") await expect(card.getByRole("status")).toContainText("One service");
      if (state === "stale") await expect(card.getByRole("status")).toContainText("26 Nov");
      if (state === "invalid") await expect(card.getByRole("alert")).toContainText("positive finite values");
      if (state === "log") await expect(card).toContainText("Logarithmic color scale");
      if (process.platform === "darwin") {
        await expect(card).toHaveScreenshot(`heatmap-${state}-${colorScheme}.png`);
      } else {
        await testInfo.attach(`heatmap-${state}-${colorScheme}`, { body: await card.screenshot(), contentType: "image/png" });
      }
      if (state === "ready") {
        await card.getByText("View cell values").click();
        const rows = card.getByRole("row");
        await expect(rows.nth(1)).toHaveText("Mon0129048");
        await expect(rows.nth(2)).toHaveText("TueNo data24110No data");
        await expect(card.getByRole("columnheader")).toHaveText(["Weekday", "00:00", "06:00", "12:00", "18:00"]);
      }
    }
  });
}
