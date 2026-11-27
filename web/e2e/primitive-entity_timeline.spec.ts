import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let origin: string;

test.beforeAll(async () => {
  server = await createServer({ server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const url = server.resolvedUrls?.local[0];
  if (!url) throw new Error("Timeline fixture server did not start");
  origin = url;
});

test.afterAll(async () => {
  await server?.close();
});

for (const colorScheme of ["light", "dark"] as const) {
  for (const [kind, message, ids] of [
    ["loading", "Loading events…", []],
    ["empty", "Filtered by production, Nov 26, 2026 (UTC).", []],
    ["error", "The query timed out. Try refreshing the dashboard.", []],
    ["partial", "Invoice events are temporarily unavailable.", ["evt_101", "evt_103"]],
    ["stale", "Last fetched 2026-11-26 14:05:00.000 UTC.", ["evt_101"]],
    ["ready", "Invoice INV-104 paid", ["evt_101", "evt_102", "evt_103"]],
  ] as const) {
    test(`entity timeline ${kind} in ${colorScheme}`, async ({ page }, testInfo) => {
      await page.emulateMedia({ colorScheme });
      await page.goto(new URL(`/fixture/primitives/entity_timeline/index.html?state=${kind}`, origin).href);
      const card = page.getByRole("region", { name: `Account activity — ${kind}` });
      await expect(card.getByText(message, { exact: true })).toBeVisible();
      await expect(card.getByText("acct_2048")).toBeVisible();
      await expect(card.getByRole("list", { name: "Requested event types" }).getByRole("listitem")).toHaveText(["account.created", "invoice.paid", "plan.changed"]);
      const events = card.locator("ol > li");
      await expect(events).toHaveCount(ids.length);
      for (const [index, id] of ids.entries()) {
        await expect(events.nth(index).getByText(id, { exact: true })).toBeVisible();
        const timestamps: Record<string, string> = {
          evt_101: "2026-11-26T14:00:00Z",
          evt_102: "2026-11-26T14:05:12Z",
          evt_103: "2026-11-26T14:32:05Z",
        };
        await expect(events.nth(index).locator("time")).toHaveAttribute("datetime", timestamps[id] ?? "missing");
      }
      await expect(card).toHaveAttribute("aria-busy", String(kind === "loading"));
      if (process.platform === "darwin") {
        await expect(card).toHaveScreenshot(`timeline-${kind}-${colorScheme}.png`);
      } else {
        await testInfo.attach(`timeline-${kind}-${colorScheme}`, { body: await card.screenshot(), contentType: "image/png" });
      }
    });
  }
}
