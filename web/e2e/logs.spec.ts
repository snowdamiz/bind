import { writeFile } from "node:fs/promises";
import { expect, test } from "@playwright/test";
import { NEEDLE, SEEDED_LOG_COUNTS, STREAM_SERVICES } from "../fixture/logs.ts";
import { isolatedProject, signInWithGitHub } from "./helpers.ts";
import { expectNewestFirst, keysInListOrder, list, number, pageToEnd, received, renderedColumn, rows, shown, trackErrors } from "./log-stream.ts";

const TAIL_RATE = 1000;
const MAX_RENDERED_ROWS = 80;

test.describe("the log stream over seeded history", () => {
  test("searches, filters and opens a line, with every part of the view in the URL", async ({ page }) => {
    const errors = trackErrors(page);
    await signInWithGitHub(page, "/acme/storefront/logs?range=24h");
    await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
    await expect(page).toHaveTitle("Logs · Storefront · Bind");
    await expect(shown(page)).toHaveText("200 lines, newest first");

    await page.getByLabel("Search log lines").fill("Refund");
    await expect(page).toHaveURL(/[?&]q=Refund(&|$)/);
    await expect(shown(page)).toHaveText("1 line, newest first");
    await rows(page).getByRole("button", { name: /refund issued for ord_4242/ }).click();

    const detail = page.getByRole("complementary", { name: "Log line" });
    await expect(detail).toBeVisible();
    await expect(detail.getByText(NEEDLE.body)).toBeVisible();
    await expect(detail.getByText("18446744073709551507")).toBeVisible();
    await detail.getByRole("button", { name: "Only this" }).first().click();
    await expect(page).toHaveURL(/[?&]f=service%3Aeq%3Acheckout(&|$)/);
    await expect(page.getByRole("list", { name: "Applied filters" })).toContainText("Service is checkout");

    await page.getByLabel("Search log lines").fill("");
    await page.getByLabel("Search log lines").press("Enter");
    await expect(page).not.toHaveURL(/[?&]q=/);
    await expect(shown(page)).toHaveText("200 lines, newest first");
    expect(new Set(await renderedColumn(page, 2))).toEqual(new Set(["checkout"]));

    await page.getByLabel("Minimum level").selectOption({ label: "Warn and above" });
    await expect(page).toHaveURL(/[?&]f=severity%3Agte%3A13(&|$)/);
    await expect.poll(async () => [...new Set(await renderedColumn(page, 1))].sort()).toEqual(["Warn"]);

    await page.reload();
    await expect(page.getByLabel("Minimum level")).toHaveValue("13");
    await expect(page.getByLabel("Time range", { exact: true })).toHaveValue("24h");
    await expect(page.getByRole("list", { name: "Applied filters" })).toContainText("Service is checkout");
    await expect(shown(page)).toHaveText(/lines?, newest first/);
    expect(new Set(await renderedColumn(page, 2))).toEqual(new Set(["checkout"]));

    await page.getByRole("button", { name: "Remove filter: Service is checkout" }).click();
    await expect(page).not.toHaveURL(/service%3Aeq/);
    await page.goBack();
    await expect(page).toHaveURL(/service%3Aeq%3Acheckout/);
    expect(errors).toEqual([]);
  });

  test("adds filters from the form and joins two values for one field", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs?range=24h");
    await expect(shown(page)).toHaveText("200 lines, newest first");
    const form = page.getByRole("form", { name: "Add a filter" });
    await form.getByLabel("Filter value").fill("search");
    await form.getByRole("button", { name: "Add filter" }).click();
    await form.getByLabel("Filter value").fill("inventory");
    await form.getByRole("button", { name: "Add filter" }).click();
    await expect(page.getByRole("list", { name: "Applied filters" })).toContainText("Service is search or inventory");
    await expect.poll(async () => [...new Set(await renderedColumn(page, 2))].sort()).toEqual(["inventory", "search"]);

    await form.getByLabel("Filter field").selectOption({ label: "Environment" });
    await form.getByLabel("Filter operator").selectOption({ label: "is not" });
    await form.getByLabel("Filter value").fill("production");
    await form.getByRole("button", { name: "Add filter" }).click();
    await expect(page).toHaveURL(/f=env%3Ane%3Aproduction/);
    await rows(page).first().getByRole("button").click();
    await expect(page.getByRole("complementary", { name: "Log line" }).getByText("staging", { exact: true })).toBeVisible();
  });

  test("pages through the whole range once each, newest first, past timestamp ties", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs?range=24h");
    await expect(shown(page)).toHaveText("200 lines, newest first");
    await pageToEnd(page);
    await expect(shown(page)).toHaveText("3,000 lines, newest first");
    const keys = await keysInListOrder(page);
    expect(keys).toHaveLength(SEEDED_LOG_COUNTS.prj_fx_storefront);
    expectNewestFirst(keys);
    const tied = keys.filter((key, i) => i > 0 && key.split("-")[0] === keys[i - 1]!.split("-")[0]);
    expect(tied.length, "the seed holds lines that share a timestamp").toBeGreaterThan(50);
    expect(await rows(page).count()).toBeLessThanOrEqual(MAX_RENDERED_ROWS);
  });

  test("keeps the list virtual on a phone, with a line open below it", async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await signInWithGitHub(page, "/acme/storefront/logs?range=24h");
    await expect(shown(page)).toHaveText("200 lines, newest first");
    expect(await rows(page).count()).toBeLessThanOrEqual(40);
    await rows(page).nth(1).getByRole("button").click();
    await expect(page.getByRole("complementary", { name: "Log line" })).toBeVisible();
    expect(await rows(page).count()).toBeLessThanOrEqual(40);
    await expect(page.getByRole("button", { name: "Load older lines" })).not.toBeInViewport();
  });

  test("explains an empty range and a search that matches nothing", async ({ page }) => {
    await signInWithGitHub(page, "/acme/payments/logs");
    await expect(page.getByText("No log lines in the last hour")).toBeVisible();
    await expect(page.getByRole("link", { name: "Install the SDK" })).toHaveAttribute("href", "/acme/payments/onboarding/install");

    await page.goto("/acme/storefront/logs?range=24h&q=zebra&f=env:eq:production");
    await expect(page.getByText("No lines match in the last 24 hours")).toBeVisible();
    await expect(page.getByText("The search “zebra” matches whole words.", { exact: false })).toBeVisible();
    await page.getByRole("button", { name: "Clear the search" }).click();
    await expect(shown(page)).toHaveText("200 lines, newest first");
    await expect(page).toHaveURL(/f=env%3Aeq%3Aproduction/);
  });

  test("reads an absolute range from a link, and says which parts of a link it ignored", async ({ page }) => {
    await signInWithGitHub(page, "/acme/storefront/logs?from=2020-01-01T00:00:00Z&until=2020-01-02T00:00:00Z&live=1&f=template:eq:7");
    await expect(page.getByLabel("Time range", { exact: true })).toHaveValue("custom");
    await expect(page.getByRole("button", { name: "Live tail" })).toBeDisabled();
    await expect(page.getByText("Live tail follows a relative range.")).toBeVisible();
    await expect(page.getByText("Part of this link was not applied")).toBeVisible();
    await expect(page.getByText("Bind ignored the filter template:eq:7, live tail, which follows a relative time range.")).toBeVisible();
    await expect(page.getByText("No log lines in this range")).toBeVisible();
  });
});

test.describe("live tail", () => {

  test("keeps filters and search usable while 1,000 lines a second arrive", async ({ page, request }, info) => {
    test.setTimeout(120_000);
    const { key, logsPath } = await isolatedProject(page, request, "busy");
    const errors = trackErrors(page);
    await page.goto(`${logsPath}?live=1`);
    await expect(page.getByText("Live", { exact: true })).toBeVisible();

    const run = `b${Date.now().toString(36)}`;
    const seconds = 8;
    const stream = request.post("/__fixture/logs/stream", {
      headers: { Authorization: `Bearer ${key}` },
      data: { rate: TAIL_RATE, seconds, run },
      timeout: 60_000,
    });
    await expect.poll(async () => number(await received(page).textContent()), { timeout: 10_000 }).toBeGreaterThan(1000);

    const form = page.getByRole("form", { name: "Add a filter" });
    const startedFilter = Date.now();
    await form.getByLabel("Filter value").fill("checkout");
    await form.getByRole("button", { name: "Add filter" }).click();
    await expect.poll(async () => [...new Set(await renderedColumn(page, 2))], { timeout: 3000, intervals: [25] }).toEqual(["checkout"]);
    const filterMs = Date.now() - startedFilter;
    await expect.poll(async () => number(await received(page).textContent()), { timeout: 5000 }).toBeGreaterThan(0);

    const search = page.getByLabel("Search log lines");
    const startedSearch = Date.now();
    await search.pressSequentially("000301", { delay: 40 });
    await expect(search).toHaveValue("000301");
    await expect(shown(page)).toHaveText("1 line, newest first", { timeout: 5000 });
    const searchMs = Date.now() - startedSearch;
    await expect(rows(page).first()).toContainText(`tail ${run} line 000301 of ${seconds * TAIL_RATE}`);

    await search.fill("");
    await search.press("Enter");
    const result = (await (await stream).json()) as { sent: number };
    expect(result.sent).toBe(seconds * TAIL_RATE);
    await expect(async () => {
      const before = number(await received(page).textContent());
      await page.waitForTimeout(300);
      expect(number(await received(page).textContent())).toBe(before);
    }).toPass({ timeout: 5000 });
    await pageToEnd(page);
    const checkoutLines = Math.ceil((seconds * TAIL_RATE) / STREAM_SERVICES.length);
    await expect(shown(page)).toHaveText(`${checkoutLines.toLocaleString("en-US")} lines, newest first`);
    expectNewestFirst(await keysInListOrder(page));

    await writeFile(info.outputPath("busy.json"), JSON.stringify({ browser: info.project.name, filterMs, searchMs }, null, 2));
    info.annotations.push({ type: "busy-ms", description: JSON.stringify({ filterMs, searchMs }) });
    expect(errors).toEqual([]);
  });

  test("reconnects after the socket drops and loses no line", async ({ page, request }) => {
    test.setTimeout(90_000);
    const { key, logsPath } = await isolatedProject(page, request, "drop");
    await page.goto(`${logsPath}?live=1`);
    await expect(page.getByText("Live", { exact: true })).toBeVisible();
    const total = 6000;
    const stream = request.post("/__fixture/logs/stream", {
      headers: { Authorization: `Bearer ${key}` },
      data: { rate: TAIL_RATE, seconds: total / TAIL_RATE, run: "drop" },
      timeout: 60_000,
    });
    await expect.poll(async () => number(await received(page).textContent()), { timeout: 10_000 }).toBeGreaterThan(1500);
    const dropped = await request.post("/__fixture/drop-live", { headers: { Authorization: `Bearer ${key}` } });
    expect(((await dropped.json()) as { dropped: number }).dropped).toBeGreaterThan(0);
    await expect(page.getByRole("status").filter({ hasText: /^Live tail disconnected\. Retrying in 1 s \(attempt 1\)$/ })).toBeVisible();
    await expect(page.getByText("Live", { exact: true })).toBeVisible({ timeout: 5000 });
    expect(((await (await stream).json()) as { sent: number }).sent).toBe(total);
    await expect(received(page)).toHaveText("6,000 new lines received", { timeout: 5000 });
    await expect(shown(page)).toHaveText("6,000 lines, newest first");
    expectNewestFirst(await keysInListOrder(page));
  });

  test("holds new lines while paused and shows them on request", async ({ page, request }) => {
    test.setTimeout(90_000);
    const { key, logsPath } = await isolatedProject(page, request, "pause");
    await page.goto(`${logsPath}?live=1`);
    await expect(page.getByText("Live", { exact: true })).toBeVisible();
    const stream = request.post("/__fixture/logs/stream", {
      headers: { Authorization: `Bearer ${key}` },
      data: { rate: TAIL_RATE, seconds: 3, run: "pause" },
      timeout: 60_000,
    });
    await expect.poll(async () => number(await received(page).textContent())).toBeGreaterThan(500);
    await page.getByRole("button", { name: "Pause", exact: true }).click();
    await expect(page.getByRole("status")).toHaveText("Live tail paused");
    await expect(page.getByText(/^Paused, [\d,]+ new lines? waiting$/)).toBeVisible();
    const heldTop = await rows(page).first().textContent();
    await stream;
    await expect(page.getByText("Paused, ", { exact: false })).toHaveText(/^Paused, [\d,]+ new lines waiting$/);
    expect(await rows(page).first().textContent(), "the list does not move while paused").toBe(heldTop);

    await page.getByRole("button", { name: /^Show [\d,]+ new lines$/ }).click();
    await expect(shown(page)).toHaveText("3,000 lines, newest first");
    await expect(rows(page).first()).toContainText("tail pause line 003000 of 3000");
    await expect(page.getByText("Live", { exact: true })).toBeVisible();
  });
});

test.describe("an API that is not fully there", () => {
  test("shows the failed logs query instead of any lines", async ({ page }) => {
    await page.route("**/v1/projects/*/logs/query", (route) => route.fulfill({ status: 404, body: "Not Found" }));
    await signInWithGitHub(page, "/acme/storefront/logs");
    await expect(page.getByText("Bind can't reach its API")).toBeVisible();
    await expect(page.getByText("/v1/projects/prj_fx_storefront/logs/query answered 404.", { exact: false })).toBeVisible();
    await expect(list(page)).toHaveCount(0);

    await page.unroute("**/v1/projects/*/logs/query");
    await page.getByRole("button", { name: "Try again" }).click();
    await expect(shown(page)).toHaveText(/lines?, newest first/);
  });

  test("refuses lines whose IDs lost digits as JSON numbers", async ({ page }) => {
    await page.route("**/v1/projects/*/logs/query", async (route) => {
      const response = await route.fetch();
      const body = (await response.json()) as { rows: Record<string, unknown>[] };
      body.rows = body.rows.map((row) => ({ ...row, rec_seq: Number(row.rec_seq) }));
      await route.fulfill({ response, json: body });
    });
    await signInWithGitHub(page, "/acme/storefront/logs?range=24h");
    await expect(page.getByText("Bind's API answered in a shape this app does not understand")).toBeVisible();
    await expect(list(page)).toHaveCount(0);
  });

  test("says when the live tail cannot connect", async ({ page }) => {
    await page.routeWebSocket("**/v1/projects/*/logs/live", (socket) => socket.close({ code: 1008, reason: "logs live is not routed" }));
    await signInWithGitHub(page, "/acme/storefront/logs?live=1");
    await expect(page.getByRole("status").filter({ hasText: /^Live tail could not connect: logs live is not routed\. Retrying in 1 s \(attempt 1\)$/ })).toBeVisible();
    await expect(page.getByRole("status").filter({ hasText: /^Live tail could not connect: logs live is not routed\. Retrying in 2 s \(attempt 2\)$/ })).toBeVisible({ timeout: 5000 });
    await expect(shown(page)).toHaveText(/lines?, newest first/);
  });
});
