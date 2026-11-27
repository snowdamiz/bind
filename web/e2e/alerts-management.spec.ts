import { AxeBuilder } from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

const base = "/acme/storefront/alerts";
const api = "/v1/projects/42/alerts";
const csrf = "alerts-fixture-csrf";
const user = "a0000000-0000-4000-8000-000000000001";
const firstVersion = "9007199254740993";
const secondVersion = "9007199254740994";
const firstSequence = "9007199254740995";
const incidentId = "c0000000-0000-4000-8000-000000000001";
const olderId = "c0000000-0000-4000-8000-000000000002";
const newestId = "c0000000-0000-4000-8000-000000000003";
const ruleId = "alr_Checkout";
const createdAt = "2026-11-27T01:00:00.123456+00:00";
const openedAt = "2026-11-27T02:00:00.123456+00:00";
const resolvedAt = "2026-11-27T02:05:00.123456+00:00";
const preciseValue = "126.123456789012345678901234567890";

const threshold = {
  spec_version: 1,
  id: ruleId,
  name: "Checkout errors",
  type: "threshold",
  enabled: true,
  severity: "warning",
  window: "5m",
  every: "1m",
  for: "0s",
  resolve_after: "5m",
  delay: "60s",
  no_data: "keep",
  incident_per: "rule",
  renotify: null,
  channels: [],
  ownership: { origin: "user", pinned: false, user_modified: [] },
  query: { builtin: "error_count", scope: { env: "production", service: "checkout" }, group_by: [] },
  condition: { measure: "error_count", op: "gt", value: 12, resolve_value: 12 },
};
const validation = { execution: "measured", source: "rollup", duration_ms: 5, rows_read: 36, result_rows: 1, statements: 1 };
const stored = { version: firstVersion, spec: threshold, validation };
const actor = { created_at: createdAt, actor_user_id: user };
const summary = {
  id: incidentId, rule_id: ruleId, rule_version: firstVersion, severity: "warning", is_test: false,
  opened_at: openedAt, resolved_at: null, acknowledged_at: null, acknowledged_by: null,
  opening_value: 14, peak_value: 14, was_silenced: false, flaps: 0,
};
const detail = {
  ...summary, rule_name: "Checkout errors", firing_since: openedAt, fingerprint_instance: null,
  instances: [{ key: "checkout", labels: { env: "production", service: "checkout" }, firing: true }],
};
const opened = {
  sequence: firstSequence, kind: "firing", occurred_at: openedAt, rule_version: firstVersion,
  instance_key: "checkout", labels: { env: "production", service: "checkout" }, value: 14,
  actor_user_id: null, window_id: null, disposition: "none",
};
const resolved = {
  ...opened, sequence: "9007199254740996", kind: "resolved", occurred_at: resolvedAt, value: null,
};

test.use({ baseURL: REAL_API_URL, locale: "en-US", timezoneId: "UTC" });

async function session(page: Page, canEdit: boolean) {
  await page.route("**/v1/session", (route) => route.fulfill({ json: {
    user: { id: user, name: "Demo", email: "demo@example.test" },
    orgs: [{ id: "org-acme", slug: "acme", name: "Acme",
      projects: [{ id: "42", slug: "storefront", name: "Storefront" }] }],
    csrf_token: csrf,
  } }));
  await page.route("**/v1/projects/42/dashboard", (route) => route.fulfill({ json: {
    revision: null, can_edit: canEdit, snapshot: { spec_version: 1, pages: [], items: [] },
  } }));
}

test("creates and edits a scoped threshold, then opens a test incident from an idempotent fire", async ({ page }) => {
  await session(page, true);
  let saved: typeof stored | null = null;
  let createdId = "";
  let fireKey: string | undefined;
  const writeVersions: (string | null)[] = [];

  await page.route(`**${api}/rules`, async (route) => {
    const request = route.request();
    if (request.method() === "GET") return route.fulfill({ json: { rules: saved ? [saved] : [] } });

    expect(request.method()).toBe("POST");
    expect(request.headers()["x-csrf-token"]).toBe(csrf);
    const input = request.postDataJSON();
    createdId = input.spec.id;
    expect(createdId).toMatch(/^alr_[a-f0-9]{32}$/);
    expect(input).toEqual({
      expected_version: null,
      spec: {
        id: createdId, spec_version: 1, type: "threshold", name: "Checkout errors", severity: "warning", enabled: true,
        query: { builtin: "error_count", scope: { env: "production", service: "checkout" } },
        condition: { measure: "error_count", op: "gt", value: 12, resolve_value: 12 },
        window: "5m", for: "0s", every: "1m", delay: "60s",
      },
    });
    writeVersions.push(input.expected_version);
    saved = { ...stored, spec: { ...threshold, id: createdId } };
    return route.fulfill({ status: 201, json: { id: createdId, version: firstVersion } });
  });

  await page.route(`**${api}/rules/*`, async (route) => {
    const request = route.request();
    expect(new URL(request.url()).pathname).toBe(`${api}/rules/${createdId}`);
    if (request.method() === "GET") return route.fulfill({ json: { ...saved, ...actor } });

    expect(request.headers()["x-csrf-token"]).toBe(csrf);
    expect(request.postDataJSON()).toEqual({
      expected_version: firstVersion,
      spec: { ...threshold, id: createdId, name: "Checkout failures", condition: { ...threshold.condition, resolve_value: 7 } },
    });
    writeVersions.push(request.postDataJSON().expected_version);
    saved = { ...stored, version: secondVersion, spec: request.postDataJSON().spec };
    return route.fulfill({ json: { id: createdId, version: secondVersion } });
  });

  await page.route(`**${api}/rules/*/test-fire`, async (route) => {
    const request = route.request();
    expect(new URL(request.url()).pathname).toBe(`${api}/rules/${createdId}/test-fire`);
    expect(request.method()).toBe("POST");
    expect(request.headers()["x-csrf-token"]).toBe(csrf);
    const body = request.postDataJSON();
    expect(body).toEqual({ expected_version: secondVersion, request_id: expect.stringMatching(
      /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/,
    ) });
    if (fireKey === undefined) {
      fireKey = body.request_id;
      return route.abort("failed");
    }
    expect(body.request_id).toBe(fireKey);
    return route.fulfill({ status: 201, json: { incident_id: incidentId } });
  });

  const testSummary = () => ({ ...summary, is_test: true, rule_id: createdId, rule_version: secondVersion });
  await page.route(`**${api}/incidents`, (route) => route.fulfill({ json: {
    incidents: fireKey ? [testSummary()] : [], next_before: null,
  } }));
  await page.route(`**${api}/incidents/${incidentId}`, (route) => route.fulfill({ json: {
    ...detail, ...testSummary(), rule_name: "Checkout failures", instances: [], opening_value: null, peak_value: null,
  } }));
  await page.route(`**${api}/incidents/${incidentId}/events`, (route) => route.fulfill({ json: {
    events: [{ ...opened, rule_version: secondVersion, actor_user_id: user, instance_key: null, labels: null, value: null }],
    next_after: null,
  } }));

  await page.goto(base);
  await expect(page.getByRole("heading", { name: "No alert rules yet" })).toBeVisible();
  await page.getByRole("link", { name: "Incident history" }).click();
  await expect(page.getByRole("heading", { name: "No incidents yet" })).toBeVisible();
  await page.getByRole("link", { name: "Rules", exact: true }).click();
  await page.getByRole("link", { name: "Create rule" }).click();
  await page.getByLabel("Rule name").fill("Checkout errors");
  await page.getByLabel("Environment").fill("production");
  await page.getByLabel("Service").fill("checkout");
  await page.getByLabel("Threshold", { exact: true }).fill("12");
  await page.getByLabel("Hold before firing").fill("0s");
  await page.getByRole("button", { name: "Create rule" }).click();
  await expect(page.getByRole("heading", { name: "Checkout errors", exact: true })).toBeFocused();
  await expect(page).toHaveURL(`${base}/rules/${createdId}`);
  await page.getByRole("link", { name: "Edit rule" }).click();
  await expect(page.getByLabel("Service")).toHaveValue("checkout");
  await page.getByLabel("Rule name").fill("Checkout failures");
  await page.getByLabel(/Recovery threshold/).fill("15");
  await page.getByRole("button", { name: "Save changes" }).click();
  await expect(page.getByRole("alert")).toContainText("at or below");
  await page.getByLabel(/Recovery threshold/).fill("7");
  await page.getByRole("button", { name: "Save changes" }).click();
  await expect(page.getByRole("heading", { name: "Checkout failures", exact: true })).toBeFocused();
  expect(writeVersions).toEqual([null, firstVersion]);

  await page.getByRole("button", { name: "Fire test incident" }).click();
  await expect(page.getByRole("alert")).toContainText("could not confirm");
  await page.getByRole("button", { name: "Retry test fire" }).click();
  await expect(page).toHaveURL(`${base}/incidents/${incidentId}`);
  await expect(page.getByRole("heading", { name: "Checkout failures" })).toBeFocused();
  await expect(page.getByText("Test", { exact: true })).toBeVisible();
  await expect(page.getByText("Test incidents resolve five minutes after opening.")).toBeVisible();
  await expect(page.getByRole("list", { name: /Incident events/ })).toContainText("Incident opened");
  await page.getByRole("link", { name: "Incident history" }).click();
  await expect(page.getByRole("link", { name: "Checkout failures" })).toHaveAttribute("href", `${base}/incidents/${incidentId}`);
  await expect(page.getByText("Test", { exact: true })).toBeVisible();
  await page.getByRole("link", { name: "Checkout failures" }).click();
  await page.reload();
  await expect(page.getByRole("heading", { name: "Checkout failures" })).toBeVisible();
});

test("loads view-only rules and preserves history and timeline cursors across detail links", async ({ page }) => {
  await session(page, false);
  await page.route(`**${api}/rules`, (route) => route.fulfill({ json: { rules: [stored] } }));
  await page.route(`**${api}/rules/${ruleId}`, (route) => route.fulfill({ json: { ...stored, ...actor } }));
  await page.route(`**${api}/incidents`, (route) => route.fulfill({ json: {
    incidents: [{ ...summary, id: newestId, opened_at: resolvedAt }, { ...summary, id: olderId }],
    next_before: olderId,
  } }));
  await page.route(`**${api}/incidents?before=${olderId}`, (route) => route.fulfill({ json: {
    incidents: [{ ...summary, opened_at: createdAt }], next_before: null,
  } }));
  await page.route(`**${api}/incidents/${incidentId}`, (route) => route.fulfill({ json: detail }));
  await page.route(`**${api}/incidents/${incidentId}/events`, (route) => route.fulfill({
    contentType: "application/json",
    body: JSON.stringify({ events: [opened], next_after: firstSequence }).replace('"value":14', `"value":${preciseValue}`),
  }));
  await page.route(`**${api}/incidents/${incidentId}/events?after=${firstSequence}`, (route) => route.fulfill({
    json: { events: [resolved], next_after: null },
  }));

  await page.goto(base);
  await expect(page.getByRole("status", { name: "Checking alert permissions" })).toHaveCount(0);
  await expect(page.getByRole("link", { name: "Create rule" })).toHaveCount(0);
  await page.getByRole("link", { name: "Checkout errors" }).click();
  await expect(page.getByRole("heading", { name: "Checkout errors" })).toBeVisible();
  await expect(page.getByRole("link", { name: "Edit rule" })).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Fire test incident" })).toHaveCount(0);
  await page.goto(`${base}/rules/${ruleId}/edit`);
  await expect(page.getByText("View-only access")).toBeVisible();
  await expect(page.getByLabel("Rule name")).toHaveCount(0);
  await page.goto(`${base}/rules/new`);
  await expect(page.getByText("View-only access")).toBeVisible();

  await page.goto(`${base}/incidents`);
  await expect(page.getByRole("list", { name: /Incidents, newest/ }).getByRole("link").first())
    .toHaveAttribute("href", `${base}/incidents/${newestId}`);
  await page.getByRole("link", { name: "Older incidents" }).click();
  await page.getByRole("link", { name: "Checkout errors" }).click();
  await expect(page).toHaveURL(`${base}/incidents/${incidentId}?before=${olderId}`);
  await expect(page.getByText("Incident opened")).toBeVisible();
  await expect(page.getByText(`Value ${preciseValue}`, { exact: true })).toBeVisible();
  await expect(page.getByRole("button", { name: "Acknowledge" })).toHaveCount(0);
  await page.getByRole("link", { name: "Later events" }).click();
  await expect(page).toHaveURL(`${base}/incidents/${incidentId}?before=${olderId}&after=${firstSequence}`);
  await expect(page.getByText("Incident resolved", { exact: true })).toBeVisible();
  await page.goBack();
  await expect(page.getByText("Incident opened")).toBeVisible();
  await page.getByRole("link", { name: "Incident history" }).click();
  await expect(page).toHaveURL(`${base}/incidents?before=${olderId}`);
});

test("keeps reads reachable, retries load failures, and reflows the editor on a narrow screen", async ({ page }) => {
  await session(page, true);
  let release = () => {};
  const gate = new Promise<void>((resolve) => { release = resolve; });
  let reads = 0;
  await page.route(`**${api}/rules`, async (route) => {
    if (++reads === 1) {
      await gate;
      return route.fulfill({ status: 503, json: { error: { code: "alert_unavailable", message: "Rule reads are temporarily unavailable." } } });
    }
    return route.fulfill({ json: { rules: [] } });
  });

  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(base, { waitUntil: "domcontentloaded" });
  try {
    await expect(page.getByText("Loading alert rules", { exact: true })).toBeVisible();
    await expect(page.getByRole("link", { name: "Incident history" })).toBeVisible();
  } finally {
    release();
  }
  await expect(page.getByRole("alert")).toContainText("Rule reads are temporarily unavailable.");
  await page.getByRole("button", { name: "Try again" }).click();
  await expect(page.getByText("No alert rules yet")).toBeVisible();
  await page.getByRole("link", { name: "Create rule" }).click();
  await expect(page.getByRole("heading", { name: "Create alert rule" })).toBeFocused();
  const width = await page.evaluate(() => ({ content: document.documentElement.scrollWidth, viewport: innerWidth }));
  expect(width.content).toBe(width.viewport);
  await page.keyboard.press("Tab");
  await expect(page.getByLabel("Rule name")).toBeFocused();
  const results = await new AxeBuilder({ page }).include("section[aria-label='Create alert rule']").analyze();
  expect(results.violations).toEqual([]);
});

test("acknowledges a live incident using its current flap count and reloads the ordered timeline", async ({ page }) => {
  await session(page, true);
  let acknowledged = false;
  await page.route(`**${api}/incidents/${incidentId}`, (route) => route.fulfill({ json: {
    ...detail, flaps: 2, acknowledged_at: acknowledged ? resolvedAt : null, acknowledged_by: acknowledged ? user : null,
  } }));
  await page.route(`**${api}/incidents/${incidentId}/events`, (route) => route.fulfill({ json: {
    events: acknowledged ? [
      opened,
      { ...resolved, kind: "acknowledged", rule_version: null, actor_user_id: user, instance_key: null, labels: null },
    ] : [opened],
    next_after: null,
  } }));
  await page.route(`**${api}/incidents/${incidentId}/acknowledge`, (route) => {
    const request = route.request();
    expect(request.method()).toBe("POST");
    expect(request.headers()["x-csrf-token"]).toBe(csrf);
    expect(request.postDataJSON()).toEqual({ expected_flaps: 2 });
    acknowledged = true;
    return route.fulfill({ json: { id: incidentId, acknowledged_at: resolvedAt, acknowledged_by: user, flaps: 2 } });
  });
  await page.goto(`${base}/incidents/${incidentId}`);
  await page.getByRole("button", { name: "Acknowledge" }).click();
  await expect(page.getByRole("list", { name: /Incident events/ }).getByRole("heading")).toHaveText([
    "Incident opened", "Incident acknowledged",
  ]);
  await expect(page.getByRole("region", { name: "Incident details" })).toContainText("By you");
});

test("preserves a high-precision saved threshold and reloads the head after a test fire conflict", async ({ page }) => {
  await session(page, true);
  let version = firstVersion;
  await page.route(`**${api}/rules/${ruleId}`, (route) => route.fulfill({
    contentType: "application/json",
    body: JSON.stringify({ ...stored, version, ...actor })
      .replace('"value":12', `"value":${preciseValue}`)
      .replace('"resolve_value":12', `"resolve_value":${preciseValue}`),
  }));
  await page.route(`**${api}/rules/${ruleId}/test-fire`, (route) => {
    expect(route.request().postDataJSON().expected_version).toBe(firstVersion);
    version = secondVersion;
    return route.fulfill({ status: 409, json: {
      error: { code: "alert_head_conflict", message: "The alert rule head changed.", fix: "Reload the rule before testing." },
    } });
  });
  await page.goto(`${base}/rules/${ruleId}`);
  await expect(page.getByText(`> ${preciseValue}`, { exact: true })).toBeVisible();
  await expect(page.getByRole("link", { name: "Edit rule" })).toHaveCount(0);
  await page.getByRole("button", { name: "Fire test incident" }).click();
  await expect(page.getByRole("alert")).toContainText("The alert rule head changed.");
  await expect(page.getByRole("button", { name: "Fire test incident" })).toBeDisabled();
  await page.getByRole("button", { name: "Reload rule" }).click();
  await expect(page.getByText(secondVersion, { exact: true })).toBeVisible();
  await page.goto(`${base}/rules/${ruleId}/edit`);
  await expect(page.getByText("This rule cannot be edited here")).toBeVisible();
  await expect(page.getByRole("button", { name: "Save changes" })).toHaveCount(0);
});
