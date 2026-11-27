import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test, type BrowserContext } from "@playwright/test";
import { build, preview } from "vite";

const origin = process.env.BIND_AUTONOMY_ORIGIN;
const work = process.env.BIND_AUTONOMY_WORK;
const owner = process.env.BIND_AUTONOMY_OWNER;
const viewer = process.env.BIND_AUTONOMY_VIEWER;

async function signIn(context: BrowserContext, url: string, cookie: string) {
  const [name, value] = cookie.split("=", 2);
  if (!name || !value) throw new Error("Expected a session cookie from the API.");
  await context.addCookies([{ name, value, url, httpOnly: true, secure: true, sameSite: "Lax" }]);
}

test("saves autonomy from project settings and renders viewers read-only", async ({ page, context }, info) => {
  if (!origin || !work || !owner || !viewer) throw new Error("Start with services/api/settings/tests/verify_autonomy.py --browser.");
  const address = new URL(origin);
  const outDir = join(work, `web-${info.project.name}`);
  const [cert, key] = await Promise.all([readFile(join(work, "browser.crt")), readFile(join(work, "browser.key"))]);
  await build({ build: { outDir } });
  const server = await preview({
    build: { outDir },
    preview: { host: address.hostname, port: Number(address.port), strictPort: true, https: { cert, key } },
  });
  try {
    const path = `${origin}/acme/payments`;
    await signIn(context, origin, owner);
    await page.goto(`${path}/dashboards`);
    await page.getByRole("navigation", { name: "Project" }).getByRole("link", { name: "Settings", exact: true }).click();
    await expect(page).toHaveURL(`${path}/settings`);
    const group = page.getByRole("region", { name: "Dashboard agent autonomy" });
    const name = info.project.name === "chromium" ? "Suggest only" : "Automatic";
    const choice = group.getByRole("radio", { name, exact: true });
    await expect(choice).not.toBeChecked();
    await choice.focus();
    await page.keyboard.press("Space");
    await expect(choice).toBeChecked();
    await group.getByRole("button", { name: "Save autonomy setting" }).click();
    await expect(group.getByRole("status")).toHaveText("Dashboard autonomy saved");
    await page.reload();
    await expect(choice).toBeChecked();

    await signIn(context, origin, viewer);
    await page.goto(`${path}/settings`);
    await expect(group).toContainText(name);
    await expect(group).toContainText("Project owners and admins can change this setting.");
    await expect(group.getByRole("button", { name: "Save autonomy setting" })).toHaveCount(0);
  } finally {
    await server.close();
  }
});
