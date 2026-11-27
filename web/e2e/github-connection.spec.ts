import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Route } from "@playwright/test";
import { REAL_API_URL } from "../playwright.config.ts";

const onboarding = "/acme/storefront/onboarding/repo";
const install = "/acme/storefront/onboarding/install";
const connect = "/v1/projects/42/github/connect";
const repositories = "/v1/projects/42/github/repositories";
const installationId = "9007199254740993";
const repoId = "9007199254740992";
const neighborId = "9007199254740993";
const linkedId = "9223372036854775807";
const callback = `${onboarding}?installation_id=${installationId}`;
const providerUrl = `https://github.com/apps/bind-fixture/installations/new?state=${"ab".repeat(32)}`;
const csrf = "github-connection-fixture-csrf";
const rows = [
  { repo_id: repoId, full_name: "acme/storefront", default_ref: "refs/heads/main", private: true, linked: false },
  { repo_id: neighborId, full_name: null, default_ref: "refs/heads/release", private: null, linked: false },
  { repo_id: linkedId, full_name: "acme/linked", default_ref: "refs/heads/main", private: false, linked: true },
];

function session(role?: string, otherRole = "viewer") {
  return {
    user: { id: "active-user", name: "Active User", email: "active@example.test" },
    orgs: [
      { id: "acme", slug: "acme", name: "Acme", role, projects: [{ id: "42", slug: "storefront", name: "Storefront" }] },
      { id: "other", slug: "other", name: "Other", role: otherRole, projects: [{ id: "43", slug: "warehouse", name: "Warehouse" }] },
    ],
    csrf_token: csrf,
  };
}

function refuse(route: Route, status: number, code: string) {
  return route.fulfill({ status, json: { error: { code, message: code } } });
}

async function assertMutation(route: Route, path: string, body: object) {
  const request = route.request();
  expect(request.url()).toBe(`${REAL_API_URL}${path}`);
  expect(request.method()).toBe("POST");
  expect(await request.allHeaders()).toMatchObject({
    origin: REAL_API_URL,
    "content-type": "application/json",
    "x-csrf-token": csrf,
  });
  expect(request.postDataJSON()).toEqual(body);
}

test.use({ baseURL: REAL_API_URL, colorScheme: "light" });

test.beforeEach(async ({ page, context }) => {
  await context.route((url) => url.origin !== REAL_API_URL, (route) => route.abort());
  await page.route("**/v1/**", (route) => { throw new Error(`Unexpected request ${route.request().method()} ${route.request().url()}`); });
  await page.route("**/v1/session", (route) => route.fulfill({ json: session("owner") }));
});

test("an owner connects and links only the exact repository selected by keyboard", async ({ page }) => {
  let starts = 0;
  let writes = 0;
  await page.route(`**${connect}`, async (route) => {
    await assertMutation(route, connect, {});
    starts += 1;
    await route.fulfill({ status: 201, json: { url: providerUrl } });
  });
  await page.route(providerUrl, async (route) => {
    expect(route.request().isNavigationRequest()).toBe(true);
    expect(route.request().frame().parentFrame()).toBeNull();
    await route.fulfill({ contentType: "text/html", body:
      `<!doctype html><meta http-equiv="refresh" content="0; url=${REAL_API_URL}${callback}">` });
  });
  await page.route(`**${repositories}?installation_id=${installationId}`, async (route) => {
    expect(route.request().method()).toBe("GET");
    await route.fulfill({ json: { installation_id: installationId, repositories: rows } });
  });
  await page.route(`**${repositories}`, async (route) => {
    await assertMutation(route, repositories, { installation_id: installationId, repo_ids: [neighborId] });
    writes += 1;
    await route.fulfill({ json: { linked_repo_ids: [neighborId] } });
  });
  await page.route("**/v1/projects/42/onboarding/install", (route) =>
    route.fulfill({ json: { ingest_origin: "https://ingest.example.test", first_record: null } }));

  await page.goto(onboarding);
  await expect(page.getByRole("heading", { name: "Connect GitHub" })).toBeFocused();
  await page.getByRole("button", { name: "Connect GitHub" }).press("Enter");
  await expect(page).toHaveURL(callback);
  const group = page.getByRole("group", { name: "Choose repositories to link" });
  const unnamed = group.getByRole("checkbox", { name: new RegExp(`Unnamed repository ID ${neighborId}`) });
  const alreadyLinked = group.getByRole("checkbox", { name: new RegExp(`acme/linked ID ${linkedId}.*Linked`) });
  await expect(unnamed).toBeVisible();
  await expect(unnamed).not.toBeChecked();
  await expect(alreadyLinked).toBeChecked();
  await expect(alreadyLinked).toBeDisabled();
  await expect(group.getByRole("checkbox")).toHaveCount(3);
  expect(starts).toBe(1);
  expect(writes).toBe(0);

  const audit = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"]).analyze();
  expect(audit.violations).toEqual([]);

  await unnamed.press("Space");
  await expect(unnamed).toBeChecked();
  await page.getByRole("button", { name: "Link selected repositories" }).press("Enter");
  await expect(page.getByRole("status")).toHaveText("1 repository linked.");
  await expect(unnamed).toBeDisabled();
  await expect(group.getByRole("checkbox", { name: /acme\/storefront/ })).not.toBeChecked();
  expect(writes).toBe(1);

  await page.getByRole("link", { name: "Continue to SDK installation" }).press("Enter");
  await expect(page).toHaveURL(install);
  await expect(page.getByRole("heading", { name: "Install the SDK" })).toBeVisible();
  await expect(page.getByRole("link", { name: "Connect GitHub" })).toHaveAttribute("href", onboarding);
});

test("a provider URL outside the installation contract is refused and can be retried", async ({ page }) => {
  const invalid = [
    providerUrl.replace("github.com", "github.com.example.test"),
    providerUrl.replace("https://", "http://"),
    providerUrl.replace("github.com", "name@github.com"),
    providerUrl.replace("github.com", "github.com:443"),
    providerUrl.replace("/new?", "/other?"),
    `${providerUrl}&redirect_uri=https://elsewhere.example.test`,
    `${providerUrl}#fragment`,
    providerUrl.slice(0, -1),
  ];
  let attempts = 0;
  let external = 0;
  await page.route((url) => url.origin !== REAL_API_URL, async (route) => { external += 1; await route.abort(); });
  await page.route(`**${connect}`, async (route) => {
    await assertMutation(route, connect, {});
    await route.fulfill({ status: 201, json: { url: invalid[attempts++] } });
  });

  await page.goto(onboarding);
  for (const [index] of invalid.entries()) {
    await page.getByRole("button", { name: index === 0 ? "Connect GitHub" : "Try connecting again" }).press("Enter");
    await expect(page.getByRole("alert")).toContainText("Couldn’t open GitHub");
    await expect(page).toHaveURL(onboarding);
    expect(attempts).toBe(index + 1);
  }
  expect(external).toBe(0);
});

test("an admin retries a failed read and link, and a singleton requires a selection", async ({ page }) => {
  await page.route("**/v1/session", (route) => route.fulfill({ json: session("admin") }));
  let reads = 0;
  let writes = 0;
  await page.route(`**${repositories}?installation_id=${installationId}`, (route) => {
    expect(route.request().method()).toBe("GET");
    if (++reads === 1) return refuse(route, 503, "temporarily_unavailable");
    if (reads === 2) return route.fulfill({ json: { installation_id: repoId, repositories: [rows[0]] } });
    return route.fulfill({ json: { installation_id: installationId, repositories: [rows[0]] } });
  });
  await page.route(`**${repositories}`, async (route) => {
    await assertMutation(route, repositories, { installation_id: installationId, repo_ids: [repoId] });
    if (++writes === 1) return refuse(route, 503, "temporarily_unavailable");
    if (writes === 2) return route.fulfill({ json: { linked_repo_ids: [neighborId] } });
    return route.fulfill({ json: { linked_repo_ids: [repoId] } });
  });

  await page.goto(callback);
  await expect(page.getByRole("alert")).toContainText("Couldn’t load GitHub repositories");
  await page.getByRole("button", { name: "Retry repository list" }).press("Enter");
  await expect(page.getByRole("alert")).toContainText("Couldn’t load GitHub repositories");
  await expect(page.getByRole("checkbox")).toHaveCount(0);
  await page.getByRole("button", { name: "Retry repository list" }).press("Enter");
  const checkbox = page.getByRole("checkbox", { name: /acme\/storefront/ });
  await expect(checkbox).toBeVisible();
  await expect(page.getByRole("button", { name: "Link selected repositories" })).toBeDisabled();
  expect(writes).toBe(0);
  await checkbox.press("Space");
  await page.getByRole("button", { name: "Link selected repositories" }).press("Enter");
  await expect(page.getByRole("alert")).toContainText("Couldn’t confirm all selected repositories");
  await expect(checkbox).toBeChecked();
  await page.getByRole("button", { name: "Retry linking repositories" }).press("Enter");
  await expect(page.getByRole("alert")).toContainText("Couldn’t confirm all selected repositories");
  await expect(checkbox).toBeChecked();
  await page.getByRole("button", { name: "Retry linking repositories" }).press("Enter");
  await expect(page.getByRole("status")).toHaveText("1 repository linked.");
  expect(writes).toBe(3);
});

test("invalid callback IDs and accounts without management permission send no GitHub API requests", async ({ page }) => {
  for (const search of ["installation_id=", "installation_id=0", "installation_id=9223372036854775808",
    `installation_id=${installationId}&installation_id=${installationId}`]) {
    await page.goto(`${onboarding}?${search}`);
    await expect(page.getByRole("alert")).toContainText("This GitHub return link is invalid");
    await expect(page.getByRole("button", { name: "Connect GitHub" })).toBeVisible();
  }

  for (const role of ["viewer", "member", undefined]) {
    await page.route("**/v1/session", (route) => route.fulfill({ json: session(role) }));
    await page.goto(callback);
    await expect(page.getByText("Only organization owners and admins can connect repositories.")).toBeVisible();
    await expect(page.getByRole("button", { name: "Connect GitHub" })).toHaveCount(0);
    await expect(page.getByRole("checkbox")).toHaveCount(0);
    await expect(page.getByRole("link", { name: "Connect later" })).toHaveAttribute("href", install);
  }
});

test("a picker refusal removes stale mutation controls", async ({ page }) => {
  await page.route(`**${repositories}?installation_id=${installationId}`, (route) =>
    route.fulfill({ json: { installation_id: installationId, repositories: [rows[0]] } }));
  await page.route(`**${repositories}`, (route) => refuse(route, 403, "github_connect_denied"));
  await page.goto(callback);
  await page.getByRole("checkbox", { name: /acme\/storefront/ }).press("Space");
  await page.getByRole("button", { name: "Link selected repositories" }).press("Enter");
  await expect(page.getByRole("alert")).toContainText("GitHub connection access was refused");
  await expect(page.getByRole("button", { name: /GitHub|repositories/ })).toHaveCount(0);
  await expect(page.getByRole("checkbox")).toHaveCount(0);
});

test("returning to a different project discards the old selection and pending result", async ({ page }) => {
  await page.route("**/v1/session", (route) => route.fulfill({ json: session("owner", "admin") }));
  await page.route(`**${repositories}?installation_id=${installationId}`, (route) =>
    route.fulfill({ json: { installation_id: installationId, repositories: [rows[0]] } }));
  let releaseLink = () => {};
  const pendingLink = new Promise<void>((resolve) => { releaseLink = resolve; });
  await page.route(`**${repositories}`, async (route) => {
    await assertMutation(route, repositories, { installation_id: installationId, repo_ids: [repoId] });
    await pendingLink;
    if (!route.request().failure()) await route.fulfill({ json: { linked_repo_ids: [repoId] } });
  });
  await page.route(`**/v1/projects/43/github/repositories?installation_id=${installationId}`, (route) =>
    route.fulfill({ json: { installation_id: installationId, repositories: [{ ...rows[0], full_name: "other/warehouse" }] } }));

  await page.goto(callback);
  await page.getByRole("checkbox", { name: /acme\/storefront/ }).press("Space");
  const submitted = page.waitForRequest((request) => request.url() === `${REAL_API_URL}${repositories}`);
  await page.getByRole("button", { name: "Link selected repositories" }).press("Enter");
  await submitted;
  await expect(page.getByRole("button", { name: "Linking repositories…" })).toBeDisabled();
  const next = `/other/warehouse/onboarding/repo?installation_id=${installationId}`;
  await page.evaluate((href) => {
    const link = document.createElement("a");
    link.href = href;
    document.body.append(link);
    link.click();
    link.remove();
  }, next);
  await expect(page).toHaveURL(next);
  releaseLink();
  await expect(page.getByRole("checkbox", { name: /acme\/storefront/ })).toHaveCount(0);
  const warehouse = page.getByRole("checkbox", { name: /other\/warehouse/ });
  await expect(warehouse).toBeEnabled();
  await expect(warehouse).not.toBeChecked();
  await expect(page.getByRole("button", { name: "Link selected repositories" })).toBeDisabled();
  await expect(page.getByRole("status")).toBeEmpty();
});

test("a session change after a refusal clears the previous caller's repositories", async ({ page }) => {
  let actor = "active-user";
  await page.route("**/v1/session", (route) => {
    const response = session(actor === "active-user" ? "owner" : "member");
    return route.fulfill({ json: { ...response, user: { ...response.user, id: actor, name: actor } } });
  });
  await page.route(`**${repositories}?installation_id=${installationId}`, (route) => {
    expect(actor).toBe("active-user");
    return route.fulfill({ json: { installation_id: installationId, repositories: [rows[0]] } });
  });
  await page.route(`**${repositories}`, (route) => {
    actor = "next-user";
    return refuse(route, 401, "unauthenticated");
  });

  await page.goto(callback);
  await page.getByRole("checkbox", { name: /acme\/storefront/ }).press("Space");
  await page.getByRole("button", { name: "Link selected repositories" }).press("Enter");
  await expect(page.getByText("next-user", { exact: true })).toBeVisible();
  await expect(page.getByText("Only organization owners and admins can connect repositories.")).toBeVisible();
  await expect(page.getByRole("checkbox")).toHaveCount(0);
  await expect(page.getByRole("button", { name: /GitHub|repositories/ })).toHaveCount(0);
});
