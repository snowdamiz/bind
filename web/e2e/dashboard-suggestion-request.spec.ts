import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page, type Route } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

const dashboards = "/acme/storefront/dashboards";
const inbox = "/acme/storefront/suggestions";
const viewerDashboards = "/other/warehouse/dashboards";
const runs = "/v1/projects/42/dashboards/runs";
const csrf = "fixture-run-csrf";
const cutoff = "1795791600000000000";
const job = "4fdf8549-c335-4dc7-b825-abd26641e4bc";
const reason = "Start with a dashboard for checkout events";
const offer = {
  id: "f4df8549-c335-4dc7-b825-abd26641e4bc", reason, score: 0.8, expected_revision: null,
  expires_at: "2027-01-01T00:00:00Z", operation_count: 1, can_accept: true,
  preview: [{ summary: "Add a checkout overview" }],
};

test.use({ baseURL: REAL_API_URL });

test.beforeEach(async ({ page }) => {
  await page.route("**/v1/**", async (route) => {
    const path = new URL(route.request().url()).pathname;
    throw new Error(`Unexpected API call: ${route.request().method()} ${path}`);
  });
  await page.route("**/v1/session", (route) => route.fulfill({ json: {
    user: { id: "member", name: "Member", email: "member@example.test" },
    orgs: [
      { id: "acme", slug: "acme", name: "Acme", projects: [{ id: "42", slug: "storefront", name: "Storefront" }] },
      { id: "other", slug: "other", name: "Other", projects: [{ id: "43", slug: "warehouse", name: "Warehouse" }] },
    ],
    csrf_token: csrf,
  } }));
  await page.route(/\/v1\/projects\/(42|43)\/dashboard$/, (route) => {
    expect(route.request().method()).toBe("GET");
    const canEdit = new URL(route.request().url()).pathname.startsWith("/v1/projects/42/");
    return route.fulfill({ json: { revision: null, can_edit: canEdit, snapshot: { spec_version: 1, pages: [], items: [] } } });
  });
});

async function handleRuns(page: Page, respond: (route: Route, id: string) => Promise<void>) {
  await page.route(`**${runs}`, async (route) => {
    const request = route.request();
    expect(request.method()).toBe("POST");
    expect(await request.allHeaders()).toMatchObject({
      origin: REAL_API_URL, "x-csrf-token": csrf, "content-type": "application/json",
    });
    const id = request.postData()?.match(/^\{"request_id":"([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})"\}$/)?.[1];
    if (!id || id === "00000000-0000-0000-0000-000000000000") throw new Error("Expected only a nonzero request UUID.");
    await respond(route, id);
  });
}

function receipt(route: Route, id: string, status: 200 | 202, fields: object = {}) {
  return route.fulfill({ status, json: {
    admission: status === 202 ? "admitted" : "replay", run_id: id, run_status: "active",
    dispatch: "pending", arrange_job_id: null, cutoff_ns: cutoff, base_revision: null, suggested: null,
    ...fields,
  } });
}

function failure(route: Route, status: 409 | 429 | 503, code: string) {
  return route.fulfill({ status, json: { error: { code, message: code } } });
}

function hold() {
  let release = () => {};
  const untilReleased = new Promise<void>((resolve) => { release = resolve; });
  return { untilReleased, release };
}

test("an editor with autoplay off requests and reviews suggestions by keyboard", async ({ page, browserName }) => {
  await page.route("**/v1/projects/42/settings/dashboard-autonomy", (route) =>
    route.fulfill({ json: { mode: "off", version: "1", can_edit: false } }));
  await page.route("**/v1/projects/42/settings/model-processing", (route) =>
    route.fulfill({ json: { enabled: false, revision: "1", can_edit: false } }));
  await page.clock.install();
  const admissions = new Set<string>();
  const ids: string[] = [];
  let staged = false;
  const admissionResponse = hold();
  await handleRuns(page, async (route, id) => {
    ids.push(id);
    if (!admissions.has(id)) {
      admissions.add(id);
      await admissionResponse.untilReleased;
      await receipt(route, id, 202);
    } else if (ids.length === 2) {
      await receipt(route, id, 200, { dispatch: "enqueued", arrange_job_id: job });
    } else {
      staged = true;
      await receipt(route, id, 200, { run_status: "finished", dispatch: "enqueued", arrange_job_id: job, suggested: 1 });
    }
  });
  await page.route("**/v1/projects/42/dashboard/suggestions", (route) => {
    expect(route.request().method()).toBe("GET");
    return route.fulfill({ json: { suggestions: staged ? [offer] : [] } });
  });

  await page.goto("/acme/storefront/settings");
  await expect(page.getByRole("region", { name: "Dashboard agent autonomy" })).toContainText("Off");
  await page.getByRole("link", { name: "Dashboards", exact: true }).press("Enter");
  await expect(page).toHaveURL(dashboards);
  const suggest = page.getByRole("button", { name: "Suggest items" });
  const status = page.getByRole("status");
  const tab = browserName === "webkit" ? "Alt+Tab" : "Tab";
  await page.getByRole("link", { name: "Edit dashboard" }).focus();
  await page.keyboard.press(tab);
  await expect(suggest).toBeFocused();
  await page.keyboard.press("Space");
  try {
    await expect(suggest).toBeDisabled();
    await expect(status).toHaveText("Checking suggestion request…");
    await page.keyboard.press("Enter");
    await page.keyboard.press("Space");
    await expect.poll(() => ids.length).toBe(1);
  } finally {
    admissionResponse.release();
  }
  await expect(status).toHaveText("Request queued. Waiting for a worker…");
  await page.clock.runFor(2_000);
  await expect(status).toHaveText("Preparing suggestions…");
  await page.clock.runFor(4_000);
  await expect(status).toHaveText("1 suggestion was prepared.");
  await expect(page.getByRole("heading", { name: "No dashboard pages yet" })).toBeVisible();
  expect(ids).toEqual(Array(3).fill(ids[0]));
  expect(admissions.size).toBe(1);
  const accessibility = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21aa", "wcag22aa"]).analyze();
  expect(accessibility.violations).toEqual([]);
  await expect(suggest).toBeFocused();
  const reviewLink = page.getByRole("link", { name: "Review suggestions" });
  await page.keyboard.press(tab);
  await expect(reviewLink).toBeFocused();
  await page.keyboard.press("Enter");
  await expect(page).toHaveURL(inbox);
  await expect(page.getByRole("heading", { name: reason })).toBeVisible();
  await page.getByRole("button", { name: "Review" }).press("Enter");
  await expect(page.getByRole("dialog", { name: "Accept this suggestion?" })).toContainText("Add a checkout overview");
  await page.keyboard.press("Escape");
  await expect(page.getByRole("button", { name: "Review" })).toBeFocused();
});

test("recovers a lost admission acknowledgement without a second admission", async ({ page }) => {
  await page.clock.install();
  const admissions = new Set<string>();
  const ids: string[] = [];
  await handleRuns(page, async (route, id) => {
    ids.push(id);
    if (!admissions.has(id)) {
      admissions.add(id);
      await route.abort("failed");
    } else if (ids.length === 2) {
      await receipt(route, id, 200, { dispatch: "enqueued", arrange_job_id: job });
    } else {
      await receipt(route, id, 200, { run_status: "finished", dispatch: "enqueued", arrange_job_id: job, suggested: 0 });
    }
  });

  await page.goto(dashboards);
  await page.getByRole("button", { name: "Suggest items" }).press("Enter");
  const status = page.getByRole("status");
  await expect(status).toHaveText("The suggestion request could not be confirmed. Retry to check the same request.");
  await page.reload();
  await expect(status).toHaveText("Retry to check your previous suggestion request.");
  expect(ids).toHaveLength(1);
  await page.getByRole("button", { name: "Retry suggestion request" }).press("Enter");
  await expect(status).toHaveText("Preparing suggestions…");
  await page.clock.runFor(2_000);
  await expect(status).toHaveText("No new suggestions were prepared.");
  await page.clock.runFor(60_000);
  expect(ids).toEqual(Array(3).fill(ids[0]));
  expect(admissions.size).toBe(1);
  await expect(page.getByRole("link", { name: "Review suggestions" })).toHaveCount(0);
});

test("keeps the request ID through quota, busy and unavailable responses and stops on a terminal receipt", async ({ page }) => {
  await page.clock.install();
  const ids: string[] = [];
  await handleRuns(page, (route, id) => {
    ids.push(id);
    switch (ids.length) {
      case 1: return failure(route, 429, "dashboard_run_quota");
      case 2: return failure(route, 409, "dashboard_run_active");
      case 3: return failure(route, 503, "dashboard_run_unavailable");
      case 4: return receipt(route, id, 202);
      default: return receipt(route, id, 200, { run_status: "deletion_changed", dispatch: "not_enqueued" });
    }
  });

  await page.goto(dashboards);
  await page.getByRole("button", { name: "Suggest items" }).press("Enter");
  const status = page.getByRole("status");
  const retry = page.getByRole("button", { name: "Retry suggestion request" });
  await expect(status).toHaveText("This project has reached its limit of six suggestion requests per hour. Try again later.");
  await page.clock.runFor(60_000);
  expect(ids).toHaveLength(1);
  await retry.press("Enter");
  await expect(status).toHaveText("Another dashboard run is active. Retry after it finishes.");
  await retry.press("Enter");
  await expect(status).toHaveText("The suggestion request could not be confirmed. Retry to check the same request.");
  await retry.press("Enter");
  await expect(status).toHaveText("Request queued. Waiting for a worker…");
  await page.clock.runFor(2_000);
  await expect(status).toHaveText("Project data changed during the request. You can request suggestions again.");
  await page.clock.runFor(60_000);
  expect(ids).toEqual(Array(5).fill(ids[0]));
  await expect(page.getByRole("link", { name: "Review suggestions" })).toHaveCount(0);
  await expect(page.getByRole("heading", { name: "No dashboard pages yet" })).toBeVisible();
});

test("aborts a held replay on a project switch and resumes it only in the editor project", async ({ page }) => {
  await page.clock.install();
  const ids: string[] = [];
  const pollResponse = hold();
  await handleRuns(page, async (route, id) => {
    ids.push(id);
    if (ids.length === 1) {
      await receipt(route, id, 202);
    } else if (ids.length === 2) {
      await pollResponse.untilReleased;
      await receipt(route, id, 200, { dispatch: "enqueued", arrange_job_id: job }).catch(() => undefined);
    } else {
      await receipt(route, id, 200, { run_status: "expired", dispatch: "not_enqueued" });
    }
  });

  await page.goto(dashboards);
  await page.getByRole("button", { name: "Suggest items" }).press("Enter");
  await expect(page.getByRole("status")).toContainText("Request queued.");
  await page.clock.runFor(2_000);
  await expect.poll(() => ids.length).toBe(2);
  try {
    const aborted = page.waitForEvent("requestfailed", (request) => new URL(request.url()).pathname === runs);
    await page.getByRole("button", { name: /switch project/ }).press("Enter");
    await page.getByRole("link", { name: "Warehouse" }).press("Enter");
    await expect(page).toHaveURL(viewerDashboards);
    await expect(page.getByRole("heading", { name: "No dashboard pages yet" })).toBeVisible();
    await aborted;
    await expect(page.getByRole("button", { name: /Suggest items|Retry suggestion request/ })).toHaveCount(0);
  } finally {
    pollResponse.release();
  }
  await page.clock.runFor(60_000);
  expect(ids).toHaveLength(2);

  await page.goto("/acme/hidden/dashboards");
  await expect(page.getByRole("heading", { name: "Project not found" })).toBeVisible();
  expect(ids).toHaveLength(2);
  await page.getByRole("button", { name: /switch project/ }).press("Enter");
  await page.getByRole("link", { name: "Storefront" }).press("Enter");
  await expect(page).toHaveURL(dashboards);
  await expect(page.getByRole("status")).toHaveText("The suggestion request expired. You can request suggestions again.");
  expect(ids).toEqual(Array(3).fill(ids[0]));
});
