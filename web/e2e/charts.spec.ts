import { expect, test } from "@playwright/test";

for (const colorScheme of ["light", "dark"] as const) {
  test(`line and bar charts in ${colorScheme}`, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto("/fixture/charts.html");
    const line = page.getByRole("img", { name: "Daily revenue" });
    const bar = page.getByRole("img", { name: "Request latency" });
    await expect(line).toHaveAccessibleDescription(/Monday to Friday/);
    await expect(bar).toHaveAccessibleDescription(/checkout/);
    await expect(line.getByText("$1,200.00", { exact: true })).toBeVisible();
    await expect(bar.getByText("600 ms", { exact: true })).toBeVisible();
    const examples = page.getByRole("region", { name: "Chart examples" });
    if (process.platform === "darwin") {
      await expect(examples).toHaveScreenshot(`charts-${colorScheme}.png`);
    } else {
      await testInfo.attach(`charts-${colorScheme}`, { body: await examples.screenshot(), contentType: "image/png" });
    }
    const initial = await line.locator("svg").innerHTML();
    await page.emulateMedia({ colorScheme: colorScheme === "light" ? "dark" : "light" });
    await expect.poll(() => line.locator("svg").innerHTML()).not.toBe(initial);
    await page.getByRole("button", { name: "Resize" }).click();
    await expect(line.locator("svg")).toHaveAttribute("width", "420");
    await page.getByRole("button", { name: "Update data" }).click();
    await expect(line.getByText("$2,500.00", { exact: true })).toBeVisible();
    await page.getByRole("button", { name: "Toggle charts" }).click();
    await expect(line).toHaveCount(0);
    await page.getByRole("button", { name: "Toggle charts" }).click();
    await expect(line.locator("svg")).toHaveAttribute("width", "420");
  });
}
