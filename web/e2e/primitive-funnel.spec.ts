import { expect, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
let origin: string;

test.beforeAll(async () => {
  server = await createServer({ mode: "fixture", server: { host: "127.0.0.1", port: 0 } });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string") throw new Error("Missing fixture server address");
  origin = `http://127.0.0.1:${address.port}`;
});

test.afterAll(async () => { await server?.close(); });

test("funnel states, conversion and optional breakdown", async ({ page }, testInfo) => {
  await page.emulateMedia({ colorScheme: "light" });
  await page.goto(origin + "/fixture/primitives/funnel/index.html");
  const card = page.getByRole("region", { name: "Signup funnel", exact: true });
  const states = [
    ["ready", "40% of previous"],
    ["loading", "Loading funnel…"],
    ["empty", "Environment = staging"],
    ["error", "Query timed out"],
    ["partial", "One source has not reported yet."],
    ["stale", "26 Nov 2026, 14:30 UTC"],
    ["breakdown", "Not applicable (zero prior)"],
  ];
  for (const [state, message] of states) {
    if (!state || !message) throw new Error("Invalid story case");
    await page.getByRole("button", { name: state, exact: true }).click();
    await expect(card.getByText(message, { exact: false }).first()).toBeVisible();
    const charts = state === "breakdown" ? 2 : ["ready", "partial", "stale"].includes(state) ? 1 : 0;
    await expect(card.locator("svg")).toHaveCount(charts);
    if (state === "ready") {
      await expect(card.getByRole("listitem")).toHaveText([/Visited.*1,200.*Entry step/, /Signed up.*600.*50%/, /Activated.*240.*40%/]);
    }
    if (state === "breakdown") {
      await expect(card.getByRole("region", { name: "Staging" }).getByText("0% of previous", { exact: true })).toBeVisible();
      await expect(card.getByRole("region", { name: "Staging" }).getByText("Not applicable (zero prior)")).toBeVisible();
    }
    if (process.platform === "darwin") await expect(card).toHaveScreenshot(`funnel-${state}.png`);
    else await testInfo.attach(`funnel-${state}`, { body: await card.screenshot(), contentType: "image/png" });
  }
});
