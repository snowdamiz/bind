import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

const path = "/acme/storefront/changelog";
const api = "/v1/projects/42/dashboard/changelog";
const revision = "9007199254740993";
const head = "9007199254740994";
const reversion = "9007199254740995";
const createReason = "Checkout volume has enough data to chart.";

const original = {
  revision,
  reverts_revision: null,
  actor: { kind: "agent", id: "run_Demo" },
  summary: "Added a checkout chart",
  changes: [{ op: "add_item", item: "itm_Checkout", reason: createReason }],
  suggested: 0,
  created_at: "2026-11-26T15:20:01.123456Z",
};

const latest = {
  ...original,
  revision: head,
  actor: { kind: "user", id: "user_member" },
  summary: "Updated the overview page",
  changes: [{ op: "change_page", page: "pg_Overview", reason: "Use the name everyone knows." }],
};

const undo = {
  ...latest,
  revision: reversion,
  reverts_revision: revision,
  summary: `Reverted dashboard revision ${revision}.`,
  changes: [{ op: "revert", items: ["itm_Checkout"], reason: "Restored the earlier version." }],
};

test.use({ baseURL: REAL_API_URL, locale: "en-US", timezoneId: "UTC" });

async function session(page: Page) {
  await page.route("**/v1/session", (route) => route.fulfill({ json: {
    user: { id: "user_member", name: "Mina Kim", email: "mina@acme.example" },
    orgs: [{ id: "org_acme", slug: "acme", name: "Acme",
      projects: [{ id: "42", slug: "storefront", name: "Storefront" }] }],
    csrf_token: "fixture-history-csrf",
  } }));
}

function revisions(page: Page) {
  return page.getByRole("list", { name: "Dashboard revisions" });
}

function revertDialog(page: Page) {
  return page.getByRole("dialog", { name: `Revert revision ${revision}?` });
}

function scan(page: Page) {
  return new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"]).analyze();
}

test.beforeEach(async ({ page }) => {
  await session(page);
});

test("reviews an older entry and reverts against the current head by keyboard", async ({ page }) => {
  let reverted = false;
  let posts = 0;
  await page.route(`**${api}**`, async (route) => {
    const request = route.request();
    if (request.method() === "POST") {
      posts += 1;
      expect(new URL(request.url()).pathname).toBe(`${api}/${revision}/revert`);
      expect(request.headers()["x-csrf-token"]).toBe("fixture-history-csrf");
      expect(request.postDataJSON()).toEqual({ expected_revision: head });
      reverted = true;
      await route.fulfill({ json: { revision: reversion } });
      return;
    }
    const before = new URL(request.url()).searchParams.get("before");
    if (before) expect(before).toBe(head);
    await route.fulfill({ json: {
      head_revision: reverted ? reversion : head,
      can_revert: true,
      entries: before ? [original] : (reverted ? [undo, latest] : [latest]),
      next_before: before ? null : head,
    } });
  });

  await page.goto(path);
  await expect(page).toHaveTitle("Changelog · Storefront · Bind");
  await expect(page.getByRole("heading", { name: latest.summary })).toBeVisible();
  await expect(revisions(page)).toContainText("You");
  await page.getByRole("link", { name: "Older revisions" }).click();
  await expect(page).toHaveURL(`${path}?before=${head}`);
  await expect(revisions(page)).toContainText(createReason);
  await expect(revisions(page)).toContainText("Agent run_Demo");
  await expect(revisions(page).locator("time")).toHaveAttribute("datetime", "2026-11-26T15:20:01.123Z");

  const open = page.getByRole("button", { name: `Revert revision ${revision}` });
  await open.focus();
  await page.keyboard.press("Enter");
  const dialog = revertDialog(page);
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("button", { name: "Cancel" })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  await expect(open).toBeFocused();
  expect(posts).toBe(0);

  await page.keyboard.press("Enter");
  await dialog.getByRole("button", { name: "Revert revision", exact: true }).focus();
  await page.keyboard.press("Enter");
  await expect(page).toHaveURL(path);
  await expect(dialog).toBeHidden();
  await expect(page.getByRole("status")).toContainText(`Reverted revision ${revision} in revision ${reversion}.`);
  await expect(page.getByRole("heading", { name: undo.summary })).toBeVisible();
  await expect(revisions(page)).toContainText(`Reverts revision ${revision}`);
  expect(posts).toBe(1);
});

test("refreshes a stale head and explains a conflicting edit", async ({ page }) => {
  const expected: unknown[] = [];
  await page.route(`**${api}**`, async (route) => {
    const request = route.request();
    if (request.method() === "GET") {
      await route.fulfill({ json: {
        can_revert: true, head_revision: expected.length ? reversion : head, entries: [original], next_before: null,
      } });
    } else {
      expected.push(request.postDataJSON());
      const error = expected.length === 1
        ? { code: "dashboard_revert_stale_head", message: "The dashboard changed during editing." }
        : { code: "dashboard_revert_conflict", message: "A later edit conflicts with this revert.",
            fix: "Review the change at /items/itm_Checkout/title" };
      await route.fulfill({ status: 409, json: { error } });
    }
  });
  await page.goto(path);
  const open = page.getByRole("button", { name: `Revert revision ${revision}` });
  const dialog = revertDialog(page);
  await open.click();
  await dialog.getByRole("button", { name: "Revert revision", exact: true }).click();
  await expect(dialog).toBeHidden();
  await expect(page.getByText("Review the latest revision before trying again.")).toBeVisible();
  await expect(page.getByText(`Current revision ${reversion}`)).toBeVisible();
  expect(expected).toEqual([{ expected_revision: head }]);
  await open.click();
  await dialog.getByRole("button", { name: "Revert revision", exact: true }).click();
  await expect(dialog.getByRole("alert")).toContainText("/items/itm_Checkout/title");
  expect(expected).toEqual([{ expected_revision: head }, { expected_revision: reversion }]);
});

test("gives viewers read access and recovers an unavailable history", async ({ page }) => {
  let calls = 0;
  await page.route(`**${api}`, (route) => {
    calls += 1;
    return calls === 1
      ? route.fulfill({ status: 503, json: { error: { code: "dashboard_read_unavailable", message: "Try again." } } })
      : route.fulfill({ json: { can_revert: false, head_revision: head, entries: [latest], next_before: null } });
  });
  await page.goto(path);
  await expect(page.getByRole("alert")).toContainText("dashboard_read_unavailable");
  await page.getByRole("button", { name: "Try again" }).click();
  await expect(revisions(page)).toContainText("Updated the overview page");
  await expect(page.getByRole("button", { name: /Revert revision/ })).toHaveCount(0);
});

for (const scheme of ["light", "dark"] as const) {
  test(`keeps the changelog and confirmation accessible in ${scheme} mode`, async ({ page }) => {
    await page.emulateMedia({ colorScheme: scheme });
    await page.route(`**${api}`, (route) => route.fulfill({ json: {
      can_revert: true, head_revision: head, entries: [original], next_before: null,
    } }));
    await page.goto(path);
    const open = page.getByRole("button", { name: `Revert revision ${revision}` });
    await expect(open).toBeVisible();
    expect((await scan(page)).violations).toEqual([]);
    await open.click();
    await expect(revertDialog(page)).toBeVisible();
    expect((await scan(page)).violations).toEqual([]);
  });
}
