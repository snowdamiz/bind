import { expect, test } from "@playwright/test";

for (const theme of ["light", "dark"] as const) {
  test(`note states in ${theme}`, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme: theme });
    await page.goto("/fixture/primitives/note/");
    for (const state of ["loading", "empty", "error", "partial", "stale", "ready"]) {
      const region = page.getByRole("region", { name: state, exact: true });
      const note = region.getByRole("article");
      await expect(note.getByRole("link", { name: "checkout runbook" })).toHaveAttribute("href", "https://example.com/runbook");
      if (process.platform === "darwin") {
        await expect(region).toHaveScreenshot(`note-${state}-${theme}.png`);
      } else {
        await testInfo.attach(`note-${state}-${theme}`, { body: await region.screenshot(), contentType: "image/png" });
      }
    }
    await expect(page.getByRole("region", { name: "ready" })).toContainText("1,240 orders with 8 errors");
    await expect(page.getByRole("region", { name: "partial" })).toContainText("1,240 orders with — errors");
    await expect(page.getByRole("region", { name: "empty" })).toContainText("Environment: staging");
    await expect(page.getByRole("region", { name: "stale" })).toContainText("1,180 orders with 0 errors");
    await expect(page.getByRole("alert")).toContainText("Refresh to try again");
  });
}
