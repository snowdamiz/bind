import { expect, test } from "@playwright/test";

for (const colorScheme of ["light", "dark"] satisfies ("light" | "dark")[]) {
  test(`alert list states in ${colorScheme}`, async ({ page }, testInfo) => {
    test.skip(!testInfo.config.metadata.alertListFixture, "Run with the alert-list fixture config until the shared fixture entry is registered.");
    await page.emulateMedia({ colorScheme });
    await page.goto("/fixture/primitives/alert_list/index.html");
    await expect(page.getByRole("region", { name: "loading" })).toHaveAttribute("aria-busy", "true");
    await expect(page.getByRole("region", { name: "empty" })).toContainText("selected rules");
    await expect(page.getByRole("alert")).toContainText("Could not load incidents");
    await expect(page.getByRole("region", { name: "partial" })).toContainText("Latency rule was unavailable");
    await expect(page.getByRole("region", { name: "partial" }).getByRole("listitem")).toHaveCount(1);
    await expect(page.getByRole("region", { name: "stale" })).toContainText("Updated 15m ago");
    const ready = page.getByRole("region", { name: "ready" });
    await expect(ready.getByRole("listitem")).toHaveCount(4);
    await expect(ready.getByText("Excluded rule")).toHaveCount(0);
    await expect(ready.getByText("Acknowledged (open)")).toBeVisible();
    await expect(ready.getByText("Opened 12m ago")).toBeVisible();
    await expect(ready.getByRole("link").first()).toHaveAttribute("href", "/demo/store/alerts/incidents/inc_1");
    await expect(ready.getByRole("link", { name: "Invalid incident identifier" })).toHaveCount(0);
    for (const kind of ["loading", "empty", "error", "partial", "stale", "ready"]) {
      const region = page.getByRole("region", { name: kind });
      const name = `alert-list-${kind}-${colorScheme}.png`;
      if (process.platform === "darwin") await expect(region).toHaveScreenshot(name);
      else await testInfo.attach(name, { body: await region.screenshot(), contentType: "image/png" });
    }
  });
}
