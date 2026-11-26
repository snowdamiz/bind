import { readdir, readFile } from "node:fs/promises";
import { expect, test } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

test.describe("the production build without the fixture", () => {
  test.use({ baseURL: REAL_API_URL });

  test("calls the relative /v1 API and shows a failure instead of falling back", async ({ page }) => {
    const sessionCall = page.waitForResponse((response) => response.url() === `${REAL_API_URL}/v1/session`);
    await page.goto("/acme/storefront/logs");
    const response = await sessionCall;
    expect(response.status()).toBe(404);
    expect(response.headers()["x-bind-fixture"]).toBeUndefined();
    await expect(page.getByRole("heading", { name: "Bind can't reach its API" })).toBeVisible();
    await expect(page.getByText("/v1/session answered 404.")).toBeVisible();
    await expect(page.getByText("Storefront")).toHaveCount(0);
  });
});

test("the shipped bundle carries no fixture code", async () => {
  const dir = new URL("../dist/assets/", import.meta.url);
  const files = (await readdir(dir)).filter((name) => name.endsWith(".js"));
  expect(files.length).toBeGreaterThan(0);
  const code = (await Promise.all(files.map((name) => readFile(new URL(name, dir), "utf8")))).join("\n");
  expect(code).toContain("/v1/session");
  for (const marker of ["__fixture", "x-bind-fixture", "bind_fixture", "Ada Lovelace", "Night Shift Labs", "ingest.example.com", "+fresh", "tpl_fxOrderPaid", "tpl_fxSearchQuery"]) {
    expect(code, `bundle contains ${marker}`).not.toContain(marker);
  }
});
