import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test } from "@playwright/test";
import { build, preview } from "vite";

const origin = process.env.BIND_ALERT_FLOW_ORIGIN;
const cookie = process.env.BIND_ALERT_FLOW_COOKIE;
const work = process.env.BIND_ALERT_FLOW_WORK;
const path = process.env.BIND_ALERT_FLOW_PATH;
const projectId = process.env.BIND_ALERT_FLOW_PROJECT;

test("creates a real alert rule and follows its test incident into history", async ({ page, context }, info) => {
  if (!origin || !cookie || !work || !path || !projectId) {
    throw new Error("Start the browser fixture with services/api/alerts/tests/verify.py --browser.");
  }
  const address = new URL(origin);
  const outDir = join(work, `web-${info.project.name}`);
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
    page.setDefaultTimeout(8_000);
    const [name, value] = cookie.split("=", 2);
    if (!name || !value) throw new Error("Expected an authenticated session cookie.");
    await context.addCookies([{ name, value, url: origin, httpOnly: true, secure: true, sameSite: "Lax" }]);

    const title = `Checkout volume ${info.project.name}`;
    await page.goto(origin + path);
    await page.getByRole("link", { name: "Create rule", exact: true }).click();
    await page.getByLabel("Rule name", { exact: true }).fill(title);
    await page.getByRole("combobox", { name: /^Metric/ }).selectOption("log_count");
    await page.getByLabel("Threshold", { exact: true }).fill("4");
    await page.getByLabel("Environment", { exact: true }).fill("production");
    const apiPath = `/v1/projects/${projectId}/alerts/rules`;
    const ruleResponse = page.waitForResponse((response) =>
      new URL(response.url()).pathname === apiPath && response.request().method() === "POST");
    await page.getByRole("button", { name: "Create rule", exact: true }).click();
    expect((await ruleResponse).status()).toBe(201);
    await expect(page.getByRole("heading", { name: title, exact: true })).toBeVisible();

    const testResponse = page.waitForResponse((response) =>
      new URL(response.url()).pathname.startsWith(apiPath + "/") && response.url().endsWith("/test-fire"));
    await page.getByRole("button", { name: "Fire test incident", exact: true }).click();
    expect((await testResponse).status()).toBe(201);
    await expect(page).toHaveURL(/\/alerts\/incidents\/[0-9a-f-]{36}$/);
    await expect(page.getByRole("heading", { name: title, exact: true })).toBeVisible();
    await expect(page.getByText("Test", { exact: true })).toBeVisible();
    await expect(page.getByText("Incident opened", { exact: true })).toBeVisible();
    await expect(page.getByRole("button", { name: "Acknowledge" })).toHaveCount(0);

    await page.getByRole("link", { name: "Incident history", exact: true }).click();
    await expect(page).toHaveURL(origin + path + "/incidents");
    const incidentList = page.getByRole("list", { name: "Incidents, newest first" });
    await expect(incidentList.getByRole("link", { name: title, exact: true })).toBeVisible();

    const filters = page.getByRole("search", { name: "Filter incidents" });
    await filters.getByRole("combobox", { name: /^State/ }).selectOption("resolved");
    await filters.getByRole("button", { name: "Apply filters" }).click();
    await expect(page).toHaveURL(origin + path + "/incidents?state=resolved");
    await expect(page.getByRole("heading", { name: "No incidents match" })).toBeVisible();
    await filters.getByRole("link", { name: "Clear filters" }).click();
    await expect(incidentList.getByRole("link", { name: title, exact: true })).toBeVisible();

    await filters.getByRole("combobox", { name: /^Rule/ }).selectOption({ label: title });
    await filters.getByRole("button", { name: "Apply filters" }).click();
    await expect(page).toHaveURL(/\/incidents\?rule_id=alr_[A-Za-z0-9]+$/);
    await expect(incidentList.getByRole("link")).toHaveCount(1);
    await incidentList.getByRole("link", { name: title, exact: true }).click();
    await page.getByRole("link", { name: "Incident history", exact: true }).click();
    await expect(page).toHaveURL(/\/incidents\?rule_id=alr_[A-Za-z0-9]+$/);
  } finally {
    await server.close();
  }
});
