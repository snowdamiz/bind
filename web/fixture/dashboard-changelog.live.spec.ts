import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test } from "@playwright/test";
import { build, preview } from "vite";

const origin = process.env.BIND_HISTORY_ORIGIN;
const cookie = process.env.BIND_HISTORY_COOKIE;
const work = process.env.BIND_HISTORY_WORK;
const target = process.env.BIND_HISTORY_TARGET;
const before = process.env.BIND_HISTORY_BEFORE;
const reverted = process.env.BIND_HISTORY_REVERTED;

test("loads older revisions and publishes a revert through the dashboard API", async ({ page, context }) => {
  if (!origin || !cookie || !work || !target || !before || !reverted) {
    throw new Error("Start the browser test with services/api/dashboard/history/verify.py --browser.");
  }
  const address = new URL(origin);
  const outDir = join(work, "web");
  const [cert, key] = await Promise.all([
    readFile(join(work, "browser.crt")),
    readFile(join(work, "browser.key")),
  ]);
  await build({ build: { outDir } });
  const server = await preview({
    build: { outDir },
    preview: { host: address.hostname, port: Number(address.port), strictPort: true, https: { cert, key } },
  });
  try {
    const [name, value] = cookie.split("=", 2);
    if (!name || !value) throw new Error("Expected a session cookie from the API.");
    await context.addCookies([{ name, value, url: origin, httpOnly: true, secure: true, sameSite: "Lax" }]);

    const path = "/acme/payments/changelog";
    await page.goto(origin + path);
    await expect(page).toHaveTitle("Changelog · Payments API · Bind");
    await page.getByRole("link", { name: "Older revisions" }).click();
    await expect(page).toHaveURL(`${origin}${path}?before=${before}`);
    await expect(page.getByRole("heading", { name: "Renamed the overview page" })).toBeVisible();
    const revisions = page.getByRole("list", { name: "Dashboard revisions" });
    await expect(revisions).toContainText("Use the name everyone knows.");
    await expect(revisions).toContainText("Agent run_History");

    const open = page.getByRole("button", { name: `Revert revision ${target}` });
    await open.focus();
    await page.keyboard.press("Enter");
    const dialog = page.getByRole("dialog", { name: `Revert revision ${target}?` });
    await expect(dialog.getByRole("button", { name: "Cancel" })).toBeFocused();
    await dialog.getByRole("button", { name: "Revert revision", exact: true }).focus();
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL(origin + path);
    await expect(page.getByRole("status")).toContainText(`Reverted revision ${target} in revision ${reverted}.`);
    await expect(page.getByRole("heading", { name: `Reverted dashboard revision ${target}.` })).toBeVisible();
    await expect(revisions).toContainText(`Reverts revision ${target}`);
  } finally {
    await server.close();
  }
});
