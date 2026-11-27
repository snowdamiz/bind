import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let fixtureURL: string;

test.beforeAll(async () => {
  server = await createServer({ mode: "fixture", server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing Vite fixture address");
  fixtureURL = "http://127.0.0.1:" + address.port + "/fixture/primitives/metric_tile/";
});
test.afterAll(async () => { await server?.close(); });

for (const colorScheme of ["light", "dark"] as const) {
  test("metric tile states in " + colorScheme, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(fixtureURL);
    const tile = (name: string) => page.getByRole("article", { name, exact: true });
    await expect(tile("Ready")).toContainText("$12,480.00");
    await expect(tile("Ready")).toContainText("+20% · Improved");
    await expect(tile("Ready").getByRole("img")).toHaveAccessibleDescription(/Day 1: \$1,200.00/);
    await expect(tile("Ready").locator("svg")).toBeVisible();
    await expect(tile("Loading")).toHaveAttribute("aria-busy", "true");
    await expect(tile("Loading")).toContainText("Loading metric");
    await expect(tile("Empty")).toContainText("env = staging");
    await expect(tile("Error").getByRole("alert")).toContainText("Query timed out");
    await expect(tile("Partial")).toContainText("One day is missing");
    await expect(tile("Partial").getByRole("img")).toHaveAccessibleDescription(/Day 2: No data/);
    await expect(tile("Partial").locator("svg")).toBeVisible();
    await expect(tile("Stale")).toContainText("12:40 UTC");
    await expect(tile("Stale")).toContainText("360 ms");
    await expect(tile("Stale")).toContainText("+20% · Worsened");
    await expect(tile("Stale").getByRole("img")).toHaveCount(0);
    await expect(tile("Zero baseline")).toContainText("$40.00 from zero");
    await expect(tile("No baseline")).toContainText("No previous period data");
    for (const state of ["Ready", "Loading", "Empty", "Error", "Partial", "Stale"]) {
      const name = state.toLowerCase() + "-" + colorScheme + ".png";
      if (process.platform === "darwin") await expect(tile(state)).toHaveScreenshot(name);
      else await testInfo.attach(name, { body: await tile(state).screenshot(), contentType: "image/png" });
    }
  });
}
