import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let url: string;
test.beforeAll(async () => {
  server = await createServer({ mode: "fixture", server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing fixture server address");
  url = `http://127.0.0.1:${address.port}/fixture/primitives/bar/`;
});
test.afterAll(async () => { await server?.close(); });

for (const kind of ["loading", "empty", "error", "partial", "stale", "ready", "vertical"]) {
  test(`bar ${kind}`, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme: "light" });
    await page.goto(url);
    const story = page.getByRole("article", { name: kind, exact: true });
    const chart = story.getByRole("img", { name: "Requests by endpoint" });
    if (["partial", "stale", "ready", "vertical"].includes(kind)) {
      await expect(chart).toHaveAccessibleDescription("Checkout: 1,240; Search: 880; Account: 415; Other (remaining): 215");
      await expect(chart.locator("svg")).toBeVisible();
      await expect(chart.getByText("Checkout", { exact: true })).toBeVisible();
    } else {
      await expect(chart).toHaveCount(0);
    }
    if (kind === "loading") await expect(story.getByRole("status")).toHaveText("Loading breakdown…");
    if (kind === "empty") await expect(story.getByRole("status")).toContainText("Environment: staging");
    if (kind === "error") await expect(story.getByRole("alert")).toContainText("The query timed out");
    if (kind === "partial") await expect(story.getByRole("status")).toContainText("One service has not reported");
    if (kind === "stale") await expect(story.getByRole("status")).toContainText("10:42 UTC");
    if (process.platform === "darwin") {
      await expect(story).toHaveScreenshot(`bar-${kind}.png`);
    } else {
      await testInfo.attach(`bar-${kind}`, { body: await story.screenshot(), contentType: "image/png" });
    }
  });
}
