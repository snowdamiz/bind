import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let url: string;
test.beforeAll(async () => {
  server = await createServer({ server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing fixture server port");
  url = `http://127.0.0.1:${address.port}/fixture/primitives/log_stream/index.html`;
});
test.afterAll(async () => { await server?.close(); });

for (const state of ["loading", "empty", "error", "partial", "stale", "ready"]) {
  for (const colorScheme of ["light", "dark"] as const) {
    test(`${state} in ${colorScheme}`, async ({ page }, testInfo) => {
      await page.emulateMedia({ colorScheme });
      await page.goto(`${url}?state=${state}`);
      const panel = page.getByRole("region", { name: "Checkout logs" });
      await expect(panel).toBeVisible();
      if (["partial", "stale", "ready"].includes(state)) {
        await expect(panel.getByRole("row")).toHaveCount(4);
        if (state === "partial") await expect(panel.getByRole("status")).toContainText("One partition did not respond.");
        if (state === "stale") await expect(panel.getByRole("status")).toContainText("last fetched 2026-11-26 15:00 UTC");
        await expect(panel.getByText("Payment provider timed out", { exact: false })).toBeVisible();
      } else {
        await expect(panel.getByRole("table")).toHaveCount(0);
        await expect(panel.getByText(state === "loading" ? "Loading matching logs…" : state === "empty" ? /service=checkout/ : /query timed out/)).toBeVisible();
      }
      if (process.platform === "darwin") await expect(panel).toHaveScreenshot(`log-stream-${state}-${colorScheme}.png`);
      else await testInfo.attach(`${state}-${colorScheme}`, { body: await panel.screenshot(), contentType: "image/png" });
    });
  }
}

test("live data, wrapping and older cursor", async ({ page }) => {
  await page.goto(`${url}?live&wrap=off`);
  const panel = page.getByRole("region", { name: "Checkout logs" });
  const body = panel.getByText("Payment provider timed out", { exact: false });
  await expect(body).toHaveCSS("white-space", "nowrap");
  await page.getByRole("button", { name: "Toggle wrap" }).click();
  await expect(body).toHaveCSS("white-space", "pre-wrap");
  await expect(panel.getByText("Live view")).toBeVisible();
  await page.getByRole("button", { name: "Receive line" }).click();
  await expect(panel.getByRole("row").nth(1)).toContainText("Payment recovered");
  await page.getByRole("button", { name: "Load older lines" }).click();
  await expect(panel.getByText("Checkout initiated")).toBeVisible();
  await expect(panel.getByRole("row").nth(1)).toContainText("Payment recovered");
  await expect(panel.getByRole("row")).toHaveCount(6);
  await expect(panel.getByText("End of range")).toBeVisible();
});
