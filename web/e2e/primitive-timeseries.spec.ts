import AxeBuilder from "@axe-core/playwright";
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

test.afterAll(async () => {
  await server?.close();
});

const cases = [
  { id: "ready", title: "Request latency · ready", hasChart: true },
  { id: "area", title: "Daily revenue · area", hasChart: true },
  { id: "stacked-bars", title: "Orders by channel · stacked-bars", hasChart: true },
  { id: "loading", title: "Request latency · loading", hasChart: false },
  { id: "empty", title: "Request latency · empty", hasChart: false },
  { id: "error", title: "Request latency · error", hasChart: false },
  { id: "partial", title: "Request latency · partial", hasChart: true },
  { id: "stale", title: "Request latency · stale", hasChart: true },
] as const;

for (const colorScheme of ["light", "dark"] as const) {
  test(`timeseries styles and states in ${colorScheme}`, async ({ page }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto(`${origin}/fixture/primitives/timeseries/index.html`);

    for (const story of cases) {
      const card = page.getByRole("region", { name: story.title, exact: true });
      await expect(card).toBeVisible();

      if (story.hasChart) {
        const chart = card.getByRole("img", { name: story.title, exact: true });
        await expect(chart.locator("svg")).toBeVisible();

        if (story.id === "ready") {
          await expect(card.getByText("Lines · 12h UTC", { exact: true })).toBeVisible();
          await expect(card.getByText("Interval: 2h", { exact: true })).toBeVisible();
          await expect(chart).toHaveAccessibleDescription(/Line time series from Nov 26, 00:00 UTC to Nov 26, 12:00 UTC/);
          await expect(chart.getByText("p95 latency", { exact: true })).toBeVisible();
          await expect(chart.getByText("p50 latency", { exact: true })).toBeVisible();
          await expect(chart.getByText("400 ms", { exact: true })).toBeVisible();
          await expect(chart.getByText("06:00", { exact: true })).toBeVisible();
          await expect(card.getByRole("list", { name: "Annotations" })).toContainText("v2.14.0");
        }

        if (story.id === "area") {
          await expect(card.getByText("Area · 7d UTC", { exact: true })).toBeVisible();
          await expect(chart).toHaveAccessibleDescription(/Area time series from Nov 20, 00:00 UTC to Nov 26, 00:00 UTC/);
          await expect(chart.getByText("$2,000.00", { exact: true })).toBeVisible();
          await expect(chart.getByText("Nov 22", { exact: true })).toBeVisible();
          await expect(card.getByRole("list", { name: "Annotations" })).toContainText("Pricing v2");
          await expect(card.getByRole("list", { name: "Annotations" })).toContainText("Webhook delay");
        }

        if (story.id === "stacked-bars") {
          await expect(card.getByText("Stacked bars · 12h UTC", { exact: true })).toBeVisible();
          await expect(chart).toHaveAccessibleDescription(/Stacked bar time series from Nov 26, 02:00 UTC to Nov 26, 12:00 UTC/);
          await expect(chart.getByText("Web", { exact: true })).toBeVisible();
          await expect(chart.getByText("Mobile", { exact: true })).toBeVisible();
          await expect(chart.getByText("API", { exact: true })).toBeVisible();
          await expect(chart.getByText("06:00", { exact: true })).toBeVisible();
        }

        if (story.id === "partial") {
          await expect(card.getByRole("status")).toContainText("One ingestion region has not reported the latest bucket.");
          await expect(chart).toHaveAccessibleDescription(/p95 latency: latest 310 ms/);
        }

        if (story.id === "stale") {
          await expect(card.getByRole("status")).toContainText("26 Nov 2026, 11:45 UTC");
          await expect(chart).toHaveAccessibleDescription(/p95 latency: latest 295 ms/);
        }
      } else {
        await expect(card.getByRole("img")).toHaveCount(0);
      }

      if (story.id === "loading") {
        await expect(card).toHaveAttribute("aria-busy", "true");
        await expect(card.getByRole("status")).toHaveText("Loading time series…");
      } else {
        await expect(card).toHaveAttribute("aria-busy", "false");
      }

      if (story.id === "empty") {
        await expect(card.getByRole("status")).toContainText("Environment = staging and service = checkout");
      }

      if (story.id === "error") {
        await expect(card.getByRole("alert")).toContainText("The query timed out. Try a shorter time range.");
      }

      const snapshotName = `timeseries-${story.id}-${colorScheme}.png`;
      if (process.platform === "darwin") {
        await expect(card).toHaveScreenshot(snapshotName);
      } else {
        await testInfo.attach(snapshotName, {
          body: await card.screenshot(),
          contentType: "image/png",
        });
      }
    }

    const axe = await new AxeBuilder({ page }).analyze();
    expect(axe.violations).toEqual([]);
  });
}
