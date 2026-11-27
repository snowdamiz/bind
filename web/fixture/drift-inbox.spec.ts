import { execFile } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import AxeBuilder from "@axe-core/playwright";
import { expect, test as base, type Locator, type Page } from "@playwright/test";
import { build, preview } from "vite";
import {
  apiHistory, apiInbox, apiReport, cookie, createDriftFixture, historyCursor, inboxCursor,
  otherRepoId, otherReportId, priorReportId, pullNumber, repoId, reportId,
} from "./drift-inbox-api.ts";

const inbox = "/acme/checkout/drift";
const history = `${inbox}/repos/${repoId}/pulls/${pullNumber}/reports`;
const report = `${history}/${reportId}`;
const otherReport = `${inbox}/repos/${otherRepoId}/pulls/${pullNumber}/reports/${otherReportId}`;
const exec = promisify(execFile);

type Site = { origin: string; api: ReturnType<typeof createDriftFixture> };
type Build = { outDir: string; cert: Buffer; key: Buffer };

const test = base.extend<{ site: Site }, { production: Build }>({
  production: [async ({}, use) => {
    const work = await mkdtemp(join(tmpdir(), "bind-drift-inbox-"));
    try {
      const outDir = join(work, "web");
      const certPath = join(work, "cert.pem");
      const keyPath = join(work, "key.pem");
      await Promise.all([
        build({ mode: "production", logLevel: "error", build: { outDir } }),
        exec("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
          "-subj", "/CN=127.0.0.1", "-keyout", keyPath, "-out", certPath]),
      ]);
      const [cert, key] = await Promise.all([readFile(certPath), readFile(keyPath)]);
      await use({ outDir, cert, key });
    } finally {
      await rm(work, { recursive: true, force: true });
    }
  }, { scope: "worker" }],
  site: async ({ production, context }, use) => {
    const api = createDriftFixture();
    const server = await preview({
      mode: "production",
      build: { outDir: production.outDir },
      preview: { host: "127.0.0.1", port: 0, https: { cert: production.cert, key: production.key } },
      plugins: [{
        name: "bind-drift-fixture",
        configurePreviewServer(server) { server.middlewares.use(api.middleware); },
      }],
    });
    try {
      const address = server.httpServer.address();
      if (!address || typeof address === "string") throw new Error("Missing local test server address.");
      const origin = `https://127.0.0.1:${address.port}`;
      await context.addCookies([{ ...cookie, url: `${origin}/`, secure: true, httpOnly: true, sameSite: "Lax" }]);
      await use({ origin, api });
      expect(api.requests.every(({ method }) => method === "GET")).toBe(true);
    } finally {
      await server.close();
    }
  },
});

async function enter(page: Page, link: Locator) {
  await link.focus();
  await expect(link).toBeFocused();
  await page.keyboard.press("Enter");
}

async function expectNoViolations(page: Page) {
  const { violations } = await new AxeBuilder({ page })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa", "best-practice"])
    .analyze();
  expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map((node) => node.target) }))).toEqual([]);
}

function reportRows(page: Page, name = "Current reports") {
  return page.getByRole("list", { name, exact: true }).getByRole("listitem");
}

function findings(page: Page) {
  return page.getByRole("list", { name: "Findings", exact: true }).locator(":scope > li");
}

test("navigates the inbox, history and findings by keyboard with exact cursors", async ({ page, site, browserName }) => {
  await page.goto(site.origin + "/acme/checkout/events");
  const driftNav = page.getByRole("navigation", { name: "Project" }).getByRole("link", { name: "Drift" });
  await enter(page, driftNav);
  const inboxHeading = page.getByRole("heading", { name: "Drift inbox" });
  await expect(inboxHeading).toBeFocused();
  await expect(driftNav).toHaveAttribute("aria-current", "page");
  await expect(reportRows(page)).toHaveCount(25);
  await expect(reportRows(page).first()).toContainText(repoId);
  await expect(reportRows(page).nth(1)).toContainText(otherRepoId);
  await expect(reportRows(page).nth(1)).toContainText(pullNumber);
  const openReport = page.getByRole("link", { name: `Report ${reportId}`, exact: true });
  await page.keyboard.press(browserName === "webkit" ? "Alt+Tab" : "Tab");
  await expect(openReport).toBeFocused();
  await page.keyboard.press("Enter");
  const detailHeading = page.getByRole("heading", { name: `Drift report ${reportId}` });
  await expect(detailHeading).toBeFocused();
  await expect(page).toHaveURL(site.origin + report);
  await expect(page.getByText("Current", { exact: true })).toBeVisible();
  await expect(findings(page)).toHaveCount(20);

  const first = findings(page).first();
  await expect(first).toContainText("Field removed");
  await expect(first).toContainText("Breaking");
  await expect(first).toContainText("fld_Total");
  await expect(first).toContainText("18446744073709551615");
  await expect(first).toContainText("9223372036854775807");
  await expect(first).toContainText("itm_Checkout25");
  await expect(first).toContainText("alr_Checkout25");
  await expect(first).toContainText("Showing 25 of 31 IDs");
  await expect(first).toContainText("Showing 25 of 26 IDs");
  await expect(first.getByRole("link")).toHaveCount(0);
  await expect(findings(page).nth(1).getByText("0 affected", { exact: true })).toHaveCount(2);
  await expect(findings(page).nth(2).getByText("Impact unknown", { exact: true })).toHaveCount(2);
  await expect(findings(page).nth(3)).toContainText("PII added");
  await expect(findings(page).nth(3)).toContainText("fld_Contact");
  await expect(findings(page).nth(3)).toContainText("Some registry IDs exceed the report display limit.");
  await expect(page.locator("time")).toHaveAttribute("datetime", "2026-11-27T14:40:37.456789Z");
  await expect(page.getByText(/Repository names, GitHub links, acknowledgement/)).toBeVisible();
  await expect(page.getByRole("main").getByRole("button")).toHaveCount(0);

  await enter(page, page.getByRole("link", { name: "Next findings" }));
  await expect(page).toHaveURL(`${site.origin}${report}?after_finding=20`);
  await expect(page.getByText("21–40 of 46")).toBeVisible();
  await expect(findings(page)).toHaveCount(20);
  await enter(page, page.getByRole("link", { name: "Next findings" }));
  await expect(page).toHaveURL(`${site.origin}${report}?after_finding=40`);
  await expect(page.getByText("41–46 of 46")).toBeVisible();
  await expect(findings(page)).toHaveCount(6);
  await expect(page.getByRole("link", { name: "Next findings" })).toHaveCount(0);
  await page.goBack();
  await expect(page.getByText("21–40 of 46")).toBeVisible();
  await enter(page, page.getByRole("link", { name: "First findings" }));
  await expect(page.getByText("1–20 of 46")).toBeVisible();

  site.api.superseded = true;
  await enter(page, page.getByRole("link", { name: "Report history", exact: true }));
  await expect(page.getByRole("heading", { name: "Drift report history" })).toBeFocused();
  await expect(page).toHaveURL(site.origin + history);
  await expect(reportRows(page, "Historical reports")).toHaveCount(25);
  await expect(reportRows(page, "Historical reports").first()).toContainText("Superseded");
  await expect(reportRows(page, "Historical reports").first()).toContainText(reportId);
  await expect(reportRows(page, "Historical reports").nth(1)).toContainText(priorReportId);
  await enter(page, page.getByRole("link", { name: "Older reports" }));
  await expect(page).toHaveURL(`${site.origin}${history}?before=${historyCursor}`);
  await expect(reportRows(page, "Historical reports")).toHaveCount(2);
  await enter(page, page.getByRole("link", { name: "Latest reports" }));
  await enter(page, openReport);
  await expect(page.getByText("Superseded", { exact: true })).toBeVisible();
  await expect(page.getByText("Current", { exact: true })).toHaveCount(0);

  site.api.superseded = false;
  await enter(page, page.getByRole("link", { name: "Back to drift inbox" }));
  await enter(page, page.getByRole("link", { name: "Older reports" }));
  await expect(page).toHaveURL(`${site.origin}${inbox}?before=${inboxCursor}`);
  await expect(reportRows(page)).toHaveCount(1);
  await enter(page, page.getByRole("link", { name: "Latest reports" }));
  await enter(page, page.getByRole("link", { name: `Report ${otherReportId}`, exact: true }));
  await expect(page).toHaveURL(site.origin + otherReport);
  await expect(page.getByText("No findings in this report.")).toBeVisible();
  expect(site.api.requests.map(({ path }) => path)).toEqual(expect.arrayContaining([
    apiInbox, `${apiInbox}?before=${inboxCursor}`, apiHistory, `${apiHistory}?before=${historyCursor}`,
    apiReport, `${apiReport}?after_finding=20`, `${apiReport}?after_finding=40`,
  ]));
});

test("clears revoked data, retries transient failures and reloads an expired session", async ({ page, site }) => {
  await page.goto(site.origin + report);
  await expect(findings(page)).toHaveCount(20);
  site.api.revoked = true;
  await enter(page, page.getByRole("link", { name: "Next findings" }));
  await expect(page.getByRole("alert")).toContainText("Drift data unavailable");
  await expect(findings(page)).toHaveCount(0);
  await expect(page.getByText("fld_Total", { exact: true })).toHaveCount(0);

  site.api.revoked = false;
  const secondPage = `${apiReport}?after_finding=20`;
  site.api.replies.set(secondPage, (send) => {
    send({ error: {
      code: "drift_inbox_unavailable", message: "Drift reports are temporarily unavailable.", fix: "Try again.",
    } }, 503);
  });
  await enter(page, page.getByRole("button", { name: "Try again" }));
  await expect(page.getByRole("alert")).toContainText("Couldn’t load drift data");
  await expect(page.getByRole("heading", { name: `Drift report ${reportId}` })).toBeFocused();
  site.api.replies.delete(secondPage);
  await enter(page, page.getByRole("button", { name: "Try again" }));
  await expect(page.getByText("21–40 of 46")).toBeVisible();

  site.api.signedIn = false;
  await enter(page, page.getByRole("link", { name: "Next findings" }));
  await expect(page).toHaveURL(`${site.origin}/login?return_to=${encodeURIComponent(report + "?after_finding=40")}`);
  await expect(page.getByRole("heading", { name: "Sign in to Bind" })).toBeVisible();
  await expect(findings(page)).toHaveCount(0);
});

test("aborts a held findings request when the project changes", async ({ page, site }) => {
  const heldPath = `${apiReport}?after_finding=20`;
  let release: (() => void) | undefined;
  site.api.replies.set(heldPath, (_response, reply) => {
    release = reply;
  });
  await page.addInitScript((path) => {
    const fetchFromBrowser = window.fetch;
    window.fetch = (input, init) => fetchFromBrowser(input, init).catch((error: unknown) => {
      if (input === path && error instanceof DOMException && error.name === "AbortError") {
        document.documentElement.dataset.aborted = path;
      }
      throw error;
    });
  }, heldPath);
  try {
    await page.goto(site.origin + report);
    await expect(findings(page)).toHaveCount(20);
    await enter(page, page.getByRole("link", { name: "Next findings" }));
    await expect(page.getByRole("status")).toContainText("Loading drift reports");
    await expect(findings(page)).toHaveCount(0);
    await expect.poll(() => Boolean(release)).toBe(true);

    await page.getByRole("button", { name: /switch project/ }).click();
    await enter(page, page.getByRole("link", { name: "Search", exact: true }));
    await expect(page).toHaveURL(site.origin + "/acme/search/drift");
    await expect(page.getByRole("heading", { name: "No drift reports yet" })).toBeVisible();
    await expect(page.locator("html")).toHaveAttribute("data-aborted", heldPath);
    release?.();
    await expect(findings(page)).toHaveCount(0);
    await expect(page.getByText("21–40 of 46")).toHaveCount(0);
  } finally {
    release?.();
  }
});

test("rejects invalid URL cursors and payloads scoped to a different pull", async ({ page, site }) => {
  for (const path of [
    `${inbox}?before=09223372036854775807`,
    `${history}?before=9223372036854775808`,
    `${inbox}?before=1&before=2`,
    `${history}/0`,
    `${report}?after_finding=2147483648`,
  ]) {
    await page.goto(site.origin + path);
    await expect(page.getByRole("alert")).toContainText("Invalid drift link");
  }
  expect(site.api.requests.filter(({ path }) => path.includes("/drift"))).toEqual([]);

  site.api.replies.set(apiReport, (send) => {
    send({
      report: {
        report_id: reportId, repo_id: otherRepoId, pull_number: pullNumber, finding_count: 0,
        head_sha: "d".repeat(40), base_sha: "e".repeat(40), merge_base_sha: null,
        published_at: "2026-11-27T14:40:37.456789Z", is_current: true,
      },
      findings: [], next_after_finding: null,
    });
  });
  await page.goto(site.origin + report);
  await expect(page.getByRole("alert")).toContainText("Couldn’t load drift data");
  await expect(page.getByText("No findings in this report.")).toHaveCount(0);
});

const themes: ("light" | "dark")[] = ["light", "dark"];
for (const colorScheme of themes) {
  test.describe(colorScheme, () => {
    test.use({ colorScheme });
    test("inbox, history, detail and empty states pass axe", async ({ page, site }, info) => {
      await page.goto(site.origin + inbox);
      await expect(reportRows(page)).toHaveCount(25);
      await expectNoViolations(page);
      await page.screenshot({ path: info.outputPath("inbox.png") });

      site.api.superseded = true;
      await page.goto(site.origin + history);
      await expect(reportRows(page, "Historical reports").first()).toContainText("Superseded");
      await expectNoViolations(page);
      await page.screenshot({ path: info.outputPath("history.png") });

      await page.goto(site.origin + report);
      await expect(findings(page)).toHaveCount(20);
      await expectNoViolations(page);
      await page.screenshot({ path: info.outputPath("report.png") });

      await page.setViewportSize({ width: 390, height: 844 });
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(390);
      await expectNoViolations(page);
      await page.screenshot({ path: info.outputPath("report-narrow.png") });

      await page.goto(site.origin + "/acme/search/drift");
      await expect(page.getByRole("heading", { name: "No drift reports yet" })).toBeVisible();
      await expectNoViolations(page);
    });
  });
}
