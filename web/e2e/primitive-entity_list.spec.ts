import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let url: string;
test.describe.configure({ mode: "serial" });
test.beforeAll(async () => {
  server = await createServer({ server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing fixture server address");
  url = "http://127.0.0.1:" + address.port + "/fixture/primitives/entity_list/";
});
test.afterAll(async () => { await server?.close(); });

for (const colorScheme of ["light", "dark"] satisfies ("light" | "dark")[]) {
  test("entity list states in " + colorScheme, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(url);
    for (const state of ["ready", "loading", "empty", "error", "partial", "stale"]) {
      const story = page.locator('[data-story="' + state + '"]');
      const card = story.getByRole("region", { name: "Accounts by revenue" });
      await expect(card).toBeVisible();
      if (process.platform === "darwin") {
        await expect(card).toHaveScreenshot("entity-list-" + state + "-" + colorScheme + ".png");
      } else {
        await testInfo.attach(state + "-" + colorScheme, { body: await card.screenshot(), contentType: "image/png" });
      }
    }
    const ready = page.locator('[data-story="ready"]');
    await expect(ready.getByRole("row").nth(1)).toContainText("acme");
    await expect(ready.getByRole("row").nth(1)).toContainText("$5,800.00");
    await expect(ready.getByRole("row").nth(3)).toContainText("—");
    await expect(ready.getByRole("link")).toHaveCount(1);
    await expect(ready.getByRole("link")).toHaveText("acme");
    await ready.getByRole("link").click();
    await expect(page).toHaveURL(/#timeline\/account\/acme$/);
    await expect(page.locator('[data-story="loading"]')).toContainText("Loading ranked entities");
    await expect(page.locator('[data-story="empty"]')).toContainText("Environment = staging");
    await expect(page.locator('[data-story="error"]').getByRole("alert")).toContainText("timed out");
    await expect(page.locator('[data-story="partial"]').getByRole("row")).toHaveCount(3);
    await expect(page.locator('[data-story="stale"]')).toContainText("26 Nov 2026, 14:00 UTC");
    const actor = page.locator('[data-story="actor"]');
    await expect(actor.getByRole("columnheader", { name: "Actor" })).toBeVisible();
    await expect(actor.getByRole("link")).toHaveCount(0);
    await expect(actor.getByRole("row").nth(1)).toContainText("actor-123");
  });
}
