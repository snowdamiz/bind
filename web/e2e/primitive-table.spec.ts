import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let url: string;
test.beforeAll(async () => {
  // Until the shared primitive fixture entry points are integrated, serve this
  // story through Vite's normal development route without changing build inputs.
  server = await createServer({ mode: "fixture", server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing fixture server address");
  url = "http://127.0.0.1:" + address.port + "/fixture/primitives/table/index.html";
});
test.afterAll(async () => { await server?.close(); });

for (const colorScheme of ["light", "dark"] as const) {
  test("table states and sorting in " + colorScheme, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(url);
    await expect(page.getByRole("status").filter({ hasText: "Loading rows" })).toBeVisible();
    await expect(page.getByText("No requests match environment: staging.")).toBeVisible();
    await expect(page.getByRole("alert")).toHaveText("Query timed out. Try a shorter time range.");
    await expect(page.getByText("Partial data · Two services have not reported yet.")).toBeVisible();
    await expect(page.getByText("Stale data · Last updated 12 minutes ago.")).toBeVisible();
    for (const state of ["Loading", "Empty", "Error", "Partial", "Stale", "Ready"]) {
      const panel = page.getByRole("region", { name: state });
      if (process.platform === "darwin") await expect(panel).toHaveScreenshot(`table-${state.toLowerCase()}-${colorScheme}.png`);
      else await testInfo.attach(`table-${state}-${colorScheme}`, { body: await panel.screenshot(), contentType: "image/png" });
    }
    const ready = page.getByRole("region", { name: "Ready" });
    const names = ready.locator("tbody tr td:first-child");
    await expect(names).toHaveText(["Checkout", "Search", "Account", "Billing"]);
    await ready.getByRole("button", { name: "Requests" }).click();
    await expect(ready.getByRole("columnheader", { name: "Requests" })).toHaveAttribute("aria-sort", "ascending");
    await expect(names).toHaveText(["Search", "Account", "Checkout", "Billing"]);
    await ready.getByRole("button", { name: "Service" }).click();
    await expect(names).toHaveText(["Account", "Billing", "Checkout", "Search"]);
    await ready.getByRole("button", { name: "View Billing" }).focus();
    await page.keyboard.press("Enter");
    await expect(page.getByLabel("Opened service")).toHaveText("Billing");
    await expect(page.getByRole("region", { name: "Stale" }).getByRole("button", { name: /View/ })).toHaveCount(0);
  });
}
