import { writeFile } from "node:fs/promises";
import { expect, test, type APIRequestContext, type Page } from "@playwright/test";
import { freshAccount, signInWithGitHub, signInWithEmail, snippet, switcher } from "./helpers.ts";

const FIRST_LOG_BUDGET_MS = 5000;

async function createProject(page: Page, request: APIRequestContext, label: string, projectName = "Storefront") {
  const account = freshAccount(label);
  await signInWithEmail(page, request, account.email);
  await expect(page).toHaveURL("/new");
  await page.getByLabel("Project name").fill(projectName);
  await page.getByRole("button", { name: "Create project" }).click();
  await page.getByRole("link", { name: "Connect later" }).click();
  return account;
}

async function keyFrom(page: Page, label: string, pattern: RegExp): Promise<string> {
  const text = (await snippet(page, label).textContent()) ?? "";
  const key = pattern.exec(text)?.[0];
  expect(key, `the ${label} holds a key`).toBeTruthy();
  return key!;
}

test("a new account names its organization and project, installs the SDK, and sees its first log within 5 seconds", async ({ page, request }, info) => {
  const account = freshAccount("orbit");
  await signInWithEmail(page, request, account.email);
  await expect(page).toHaveURL("/new");
  await expect(page.getByRole("heading", { name: "Create your project" })).toBeVisible();
  await expect(page.getByLabel("Organization name")).toHaveValue(account.org);
  await expect(page.getByLabel("Project name")).toHaveValue(`${account.org} app`);
  await expect(page.getByText(`Its address will be /${account.orgSlug}/${account.orgSlug}-app`)).toBeVisible();

  await page.getByLabel("Project name").fill("Storefront");
  await expect(page.getByText(`Its address will be /${account.orgSlug}/storefront`)).toBeVisible();
  await page.getByRole("button", { name: "Create project" }).click();

  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/onboarding/repo`);
  await expect(page.getByRole("button", { name: "Connect GitHub" })).toBeVisible();
  await page.getByText("Save your ingest keys before opening GitHub").click();
  const savedKey = await keyFrom(page, "server ingest key", /bsk_[0-9A-Za-z]{8}_[0-9A-Za-z]+/);
  await page.getByRole("link", { name: "Connect later" }).click();
  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/onboarding/install`);
  await expect(page.getByRole("heading", { name: "Install the SDK", level: 1 })).toBeVisible();
  await expect(page).toHaveTitle("Install the SDK · Storefront · Bind");
  await expect(switcher(page)).toContainText("Storefront");
  await expect(page.getByRole("radio", { name: "Node" })).toBeChecked();
  await expect(page.getByText("Copy your key now")).toBeVisible();
  const serverKey = await keyFrom(page, "environment variable", /bsk_[0-9A-Za-z]{8}_[0-9A-Za-z]+/);
  expect(serverKey).toBe(savedKey);
  await expect(snippet(page, "node code")).toContainText(`service: "storefront", env: "production"`);

  await page.getByRole("radio", { name: "Swift app" }).check();
  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/onboarding/install?stack=swift`);
  const publicKey = await keyFrom(page, "swift code", /bpk_[0-9A-Za-z]{8}_[0-9A-Za-z]+/);
  await expect(snippet(page, "swift code")).not.toContainText(serverKey);

  await page.getByRole("radio", { name: "OpenTelemetry" }).check();
  await expect(snippet(page, "environment variables")).toContainText(`Authorization=Bearer%20${serverKey}`);
  await expect(snippet(page, "environment variables")).toContainText("https://ingest.example.com/otlp/v1/logs");

  const panel = page.getByRole("region", { name: "Waiting for the first log" });
  await expect(panel).toBeVisible();

  const refused = await request.post("/__fixture/ingest", {
    headers: { Authorization: `Bearer ${publicKey}` },
    data: { service: "someone-else", env: "production", body: "wrong service" },
  });
  expect(refused.status(), "a public key only sends for its own service").toBe(403);

  const sent = await request.post("/__fixture/ingest", {
    headers: { Authorization: `Bearer ${serverKey}` },
    data: { service: "storefront", env: "production", release: "1.0.0", severity: 9, body: "Bind is connected" },
  });
  expect(sent.status()).toBe(202);
  const acceptedAt = Date.now();

  const received = page.getByRole("region", { name: "First log received" });
  await expect(received).toBeVisible({ timeout: FIRST_LOG_BUDGET_MS });
  const elapsedMs = Date.now() - acceptedAt;
  info.annotations.push({ type: "first-log-ms", description: String(elapsedMs) });
  await writeFile(info.outputPath("first-log.json"), JSON.stringify({ browser: info.project.name, elapsedMs, budgetMs: FIRST_LOG_BUDGET_MS }));

  await expect(page.getByRole("status").filter({ hasText: "First log received from storefront." })).toBeAttached();
  await expect(received.getByText("Bind is connected")).toBeVisible();
  await expect(received.getByText("1.0.0")).toBeVisible();
  await expect(received.getByText("Info")).toBeVisible();
  await expect(received.getByText("Bind has no repo to match it against yet.", { exact: false })).toBeVisible();

  await page.reload();
  await expect(page.getByRole("region", { name: "First log received" })).toBeVisible();
  await expect(page.getByText("Your keys were shown once")).toBeVisible();
  await expect(page.getByRole("radio", { name: "OpenTelemetry" })).toBeChecked();
  await expect(snippet(page, "environment variables")).toContainText("Bearer%20<your server key>");
  await expect(page.locator("body")).not.toContainText(serverKey);

  await page.getByRole("link", { name: "Open logs" }).click();
  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/logs`);
  await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();

  await page.goto("/");
  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/dashboards`);
});

test("a record that lands while the page is closed shows when it opens", async ({ page, request }) => {
  const account = await createProject(page, request, "early");
  await expect(page.getByRole("region", { name: "Waiting for the first log" })).toBeVisible();
  const serverKey = await keyFrom(page, "environment variable", /bsk_[0-9A-Za-z]{8}_[0-9A-Za-z]+/);

  await page.goto(`/${account.orgSlug}/storefront/dashboards`);
  const sent = await request.post("/__fixture/ingest", {
    headers: { Authorization: `Bearer ${serverKey}` },
    data: { body: { message: "worker started", queue: "emails" } },
  });
  expect(sent.status()).toBe(202);

  await page.goto(`/${account.orgSlug}/storefront/onboarding/install`);
  const received = page.getByRole("region", { name: "First log received" });
  await expect(received).toBeVisible();
  await expect(received.getByText('"queue": "emails"')).toBeVisible();
  await expect(received.getByText("Not set")).toBeVisible();
});

test("a record sent while the live socket is down shows once it reconnects", async ({ page, request }) => {
  await createProject(page, request, "reconnect");
  await expect(page.getByRole("region", { name: "Waiting for the first log" })).toBeVisible();
  const serverKey = await keyFrom(page, "environment variable", /bsk_[0-9A-Za-z]{8}_[0-9A-Za-z]+/);
  const auth = { Authorization: `Bearer ${serverKey}` };

  expect((await request.post("/__fixture/drop-live", { headers: auth })).status()).toBe(200);
  await expect(page.getByRole("status").filter({ hasText: "Reconnecting to Bind" })).toBeVisible();
  expect((await request.post("/__fixture/ingest", { headers: auth, data: { body: "sent while offline" } })).status()).toBe(202);

  const received = page.getByRole("region", { name: "First log received" });
  await expect(received.getByText("sent while offline")).toBeVisible({ timeout: FIRST_LOG_BUDGET_MS });
});

test("a taken organization URL name is refused with the API's fix, and a new name goes through", async ({ page, request }) => {
  const account = freshAccount("taken");
  await signInWithEmail(page, request, account.email);
  await expect(page).toHaveURL("/new");

  await page.getByLabel("Organization name").fill("Acme");
  await page.getByRole("button", { name: "Create project" }).click();

  const orgUrl = page.getByLabel("Organization URL name");
  await expect(orgUrl).toBeFocused();
  await expect(orgUrl).toHaveAttribute("aria-invalid", "true");
  await expect(page.getByText("The organization URL name acme is taken. Choose another URL name for your organization.")).toBeVisible();
  await expect(page).toHaveURL("/new");

  await orgUrl.fill(account.orgSlug);
  await page.getByRole("button", { name: "Create project" }).click();
  await page.getByRole("link", { name: "Connect later" }).click();
  await expect(page).toHaveURL(`/${account.orgSlug}/${account.orgSlug}-app/onboarding/install`);
  await expect(switcher(page)).toContainText("Acme");
});

test("the form names each field it cannot send, before calling the API", async ({ page, request }) => {
  const account = freshAccount("checks");
  await signInWithEmail(page, request, account.email);
  const calls: string[] = [];
  page.on("request", (req) => {
    if (req.url().endsWith("/v1/onboarding")) calls.push(req.method());
  });

  await page.getByLabel("Organization name").fill(" ");
  await page.getByRole("button", { name: "Create project" }).click();
  await expect(page.getByLabel("Organization name")).toBeFocused();
  await expect(page.getByText("Name your organization.")).toBeVisible();
  await expect(page.getByLabel("Organization URL name")).toBeHidden();

  await page.getByLabel("Organization name").fill(account.org);
  await page.getByText("Addresses, service and environment").click();
  await page.getByLabel("Project URL name").fill("settings");
  await page.getByLabel("Service").fill("my service");
  await page.getByRole("button", { name: "Create project" }).click();
  await expect(page.getByLabel("Project URL name")).toBeFocused();
  await expect(page.getByText("“settings” is taken by a page of the app. Choose another.")).toBeVisible();
  await expect(page.getByLabel("Service")).toHaveAttribute("aria-invalid", "true");
  expect(calls).toEqual([]);
});

test("a signed-out visit to /new asks to sign in first", async ({ page }) => {
  await page.goto("/new");
  await expect(page).toHaveURL("/login?return_to=%2Fnew");
});

test("the stack picker works from the keyboard and lives in the URL", async ({ page }) => {
  await signInWithGitHub(page, "/acme/payments/onboarding/install");
  const node = page.getByRole("radio", { name: "Node" });
  await expect(node).toBeChecked();
  await node.focus();
  await page.keyboard.press("ArrowRight");
  await expect(page.getByRole("radio", { name: "Swift app" })).toBeChecked();
  await expect(page).toHaveURL("/acme/payments/onboarding/install?stack=swift");
  await expect(snippet(page, "swift code")).toContainText(`Bind.start(key: "<your public key>", service: "payments", env: "production")`);

  await page.goto("/acme/payments/onboarding/install?stack=otel");
  await expect(page.getByRole("radio", { name: "OpenTelemetry" })).toBeChecked();
  await page.goto("/acme/payments/onboarding/install?stack=cobol");
  await expect(page.getByRole("radio", { name: "Node" })).toBeChecked();
});

test("copying a snippet puts exactly its text on the clipboard", async ({ page, context, browserName }) => {
  test.skip(browserName !== "chromium", "Only Chromium lets a test read the clipboard back.");
  await context.grantPermissions(["clipboard-read", "clipboard-write"]);
  await signInWithGitHub(page, "/acme/payments/onboarding/install");
  await page.getByRole("button", { name: "Copy install command" }).click();
  await expect(page.getByRole("status").filter({ hasText: "Copied to the clipboard." })).toBeAttached();
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe("npm install @bind/node");
});

test("after 3 quiet minutes the page offers bind doctor", async ({ page }) => {
  await page.clock.install();
  await signInWithGitHub(page, "/acme/payments/onboarding/install");
  await expect(page.getByRole("region", { name: "Waiting for the first log" })).toBeVisible();
  await expect(page.getByText("Nothing after 3 minutes?")).toHaveCount(0);
  await page.clock.fastForward("02:50");
  await expect(page.getByText("Nothing after 3 minutes?")).toHaveCount(0);
  await page.clock.fastForward("00:15");
  await expect(page.getByText("Nothing after 3 minutes?")).toBeVisible();
  await expect(snippet(page, "doctor command")).toHaveText("npx @bind/cli doctor");
});

test("a first record says whether it matched a logging call in the repo", async ({ page }) => {
  await signInWithGitHub(page, "/acme/storefront/onboarding/install");
  const matched = page.getByRole("region", { name: "First log received" });
  await expect(matched.getByText("Matched the logging call at src/checkout/pay.ts:88 in your repo.")).toBeVisible();
  await expect(matched.getByText("order ord_8812 paid 4599 in 212ms")).toBeVisible();
  await expect(matched.getByText("storefront-web", { exact: true })).toBeVisible();

  await page.goto("/night-shift/ios-app/onboarding/install");
  const unmatched = page.getByRole("region", { name: "First log received" });
  await expect(unmatched.getByText("No logging call in your repo matches this record yet.", { exact: false })).toBeVisible();
  await expect(unmatched.getByText("Warn")).toBeVisible();
  await expect(unmatched.getByText('"entries": 512')).toBeVisible();
});

test("a failed install request explains itself and recovers on retry", async ({ page }) => {
  let failures = 1;
  await page.route("**/v1/projects/*/onboarding/install", async (route) => {
    if (failures-- > 0) {
      await route.fulfill({ status: 500, json: { error: { code: "internal", message: "The api had a problem.", fix: "Try again." } } });
    } else {
      await route.fallback();
    }
  });
  await signInWithGitHub(page, "/acme/payments/onboarding/install");
  await expect(page.getByRole("alert")).toContainText("answered 500 (internal). The api had a problem.");
  await page.getByRole("button", { name: "Try again" }).click();
  await expect(page.getByRole("region", { name: "Waiting for the first log" })).toBeVisible();
  await expect(page.getByRole("radio", { name: "Node" })).toBeChecked();
});

test("leaving the install page drops the new keys from memory", async ({ page, request }) => {
  const account = await createProject(page, request, "leave");
  const serverKey = await keyFrom(page, "environment variable", /bsk_[0-9A-Za-z]{8}_[0-9A-Za-z]+/);
  await page.getByRole("navigation", { name: "Project" }).getByRole("link", { name: "Logs" }).click();
  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/logs`);
  await page.goBack();
  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/onboarding/install`);
  await expect(page.getByText("Your keys were shown once")).toBeVisible();
  await expect(page.locator("body")).not.toContainText(serverKey);
});

test("an install page whose session has ended sends the user to sign in", async ({ page, context }) => {
  await signInWithGitHub(page, "/acme/payments/dashboards");
  await context.clearCookies();
  await page.evaluate(() => {
    const link = document.createElement("a");
    link.href = "/acme/payments/onboarding/install";
    document.body.append(link);
    link.click();
  });
  await expect(page).toHaveURL("/login?return_to=%2Facme%2Fpayments%2Fonboarding%2Finstall");
});
