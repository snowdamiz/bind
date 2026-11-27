import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test as base, type BrowserContext } from "@playwright/test";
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

const test = base.extend<{ settings: { url: string; viewer: string } }>({
  settings: async ({ context }, use, info) => {
    if (!origin || !work || !owner || !viewer) {
      throw new Error("Run the API settings gate with --browser to start this fixture.");
    }
    const address = new URL(origin);
    const outDir = join(work, `web-${info.project.name}`);
    const [cert, key] = await Promise.all([readFile(join(work, "browser.crt")), readFile(join(work, "browser.key"))]);
    await build({ build: { outDir } });
    const server = await preview({
      build: { outDir },
      preview: { host: address.hostname, port: Number(address.port), strictPort: true, https: { cert, key } },
    });
    try {
      await signIn(context, origin, owner);
      await use({ url: `${origin}/acme/payments/settings`, viewer });
    } finally {
      await server.close();
    }
  },
});

test("saves autonomy from project settings and renders viewers read-only", async ({ page, context, settings }, info) => {
  await page.goto(new URL("dashboards", settings.url).href);
  await page.getByRole("navigation", { name: "Project" }).getByRole("link", { name: "Settings", exact: true }).click();
  await expect(page).toHaveURL(settings.url);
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

  await signIn(context, new URL(settings.url).origin, settings.viewer);
  await page.goto(settings.url);
  await expect(group).toContainText(name);
  await expect(group).toContainText("Project owners and admins can change this setting.");
  await expect(group.getByRole("button", { name: "Save autonomy setting" })).toHaveCount(0);
});

test("disables model processing through the Settings control", async ({ page, context, settings }) => {
  await page.goto(settings.url);
  const group = page.getByRole("region", { name: "Model processing" });
  await expect(group.getByRole("radio", { name: "Enabled", exact: true })).toBeChecked();
  const disabled = group.getByRole("radio", { name: "Disabled", exact: true });
  await disabled.focus();
  await page.keyboard.press("Space");
  const save = group.getByRole("button", { name: "Save model processing" });
  await save.focus();
  await page.keyboard.press("Enter");
  await expect(group.getByText("Model processing saved", { exact: true })).toBeVisible();
  await page.reload();
  await expect(disabled).toBeChecked();

  await signIn(context, new URL(settings.url).origin, settings.viewer);
  await page.goto(settings.url);
  await expect(group).toContainText("Model processing is disabled.");
  await expect(save).toHaveCount(0);
});
