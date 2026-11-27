import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test } from "@playwright/test";
import { build, preview } from "vite";

const origin = process.env.BIND_SUGGESTIONS_ORIGIN;
const cookie = process.env.BIND_SUGGESTIONS_COOKIE;
const work = process.env.BIND_SUGGESTIONS_WORK;

test("opens the real dashboard inbox and decides suggestions by keyboard", async ({ page, context }, info) => {
  if (!origin || !cookie || !work) {
    throw new Error("Start this fixture with services/api/dashboard/suggestions/verify.py --browser.");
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
    const [name, value] = cookie.split("=", 2);
    if (!name || !value) throw new Error("Expected a session cookie from the API.");
    await context.addCookies([{ name, value, url: origin, httpOnly: true, secure: true, sameSite: "Lax" }]);
    const projectPath = "/acme/payments";
    await page.goto(`${origin}${projectPath}/dashboards`);
    await page.getByRole("navigation", { name: "Project" }).getByRole("link", { name: "Suggestions", exact: true }).click();
    const heading = page.getByRole("heading", { name: "Dashboard suggestions" });
    await expect(heading).toBeVisible();
    await expect(page).toHaveURL(`${origin}${projectPath}/suggestions`);
    const card = page.getByRole("listitem").filter({ hasText: `Review the ${info.project.name} order overview.` });
    await expect(card).toContainText("Score 74%");
    const open = card.getByRole("button", { name: "Dismiss", exact: true });
    await open.focus();
    await page.keyboard.press("Enter");
    const dialog = page.getByRole("dialog", { name: "Dismiss this suggestion?" });
    await expect(dialog.getByRole("button", { name: "Cancel" })).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(open).toBeFocused();
    await page.keyboard.press("Enter");
    await dialog.getByRole("button", { name: "Dismiss suggestion" }).focus();
    await page.keyboard.press("Enter");
    await expect(page.getByRole("status").filter({ hasText: "Suggestion dismissed" })).toBeVisible();
    await expect(card).toHaveCount(0);
    await expect(heading).toBeFocused();

    const blank = info.project.name === "chromium";
    const target = `${origin}/acme/${blank ? "empty" : "rename"}`;
    await page.goto(`${target}/suggestions`);
    const offer = page.getByRole("listitem").filter({
      hasText: blank ? "Add an order overview." : "Rename the order overview.",
    });
    const review = offer.getByRole("button", { name: "Review" });
    await review.focus();
    await page.keyboard.press("Enter");
    const acceptance = page.getByRole("dialog", { name: "Accept this suggestion?" });
    await expect(acceptance).toContainText(blank ? "Add the order overview." : "Name the order overview.");
    await expect(acceptance.getByRole("button", { name: "Cancel" })).toBeFocused();
    await acceptance.getByRole("button", { name: "Accept suggestion" }).focus();
    const posted = page.waitForResponse((response) => response.request().method() === "POST" && response.url().endsWith("/accept"));
    await page.keyboard.press("Enter");
    const response = await posted;
    expect(response.ok(), await response.text()).toBe(true);
    await expect(page.getByRole("status").filter({ hasText: `Suggestion accepted in revision ${blank ? 1 : 2}` })).toBeVisible();
    await expect(offer).toHaveCount(0);
    await expect(heading).toBeFocused();
    await page.goto(`${target}/dashboards`);
    await expect(page.getByRole("heading", { name: "Order overview" })).toBeVisible();
  } finally {
    await server.close();
  }
});
