import { expect, test, type Page, type Request, type Response } from "@playwright/test";
import { signInWithGitHub } from "./helpers.ts";

const START = "/v1/auth/github/start";
const CALLBACK = "/v1/auth/github/callback";
const CONFIRM = "/v1/auth/github/confirm";

const pathIs = (path: string) => (r: Request | Response) => new URL(r.url()).pathname === path;

function callbackRedirect(page: Page): Promise<URL> {
  return page.waitForResponse(pathIs(CALLBACK)).then((r) => new URL(r.headers().location ?? "", r.url()));
}

test("GitHub sign-in posts its start and confirm, and returns to the page that asked for it", async ({ page }) => {
  const responses: Response[] = [];
  const confirms: Request[] = [];
  const logs: string[] = [];
  page.on("response", (r) => responses.push(r));
  page.on("request", (r) => pathIs(CONFIRM)(r) && confirms.push(r));
  page.on("console", (m) => logs.push(m.text()));
  await page.addInitScript((confirmPath) => {
    const send = window.fetch.bind(window);
    const addresses: string[] = [];
    Object.assign(window, { addressesAtConfirm: addresses });
    window.fetch = (input, init) => {
      if (new URL(String(input), location.href).pathname === confirmPath) addresses.push(location.href);
      return send(input, init);
    };
  }, CONFIRM);

  await page.goto("/acme/storefront/alerts");
  await expect(page).toHaveURL("/login?return_to=%2Facme%2Fstorefront%2Falerts");
  const start = page.waitForRequest(pathIs(START));
  const redirect = callbackRedirect(page);
  await page.getByRole("button", { name: "Continue with GitHub" }).click();

  const startRequest = await start;
  expect(startRequest.method()).toBe("POST");
  expect(await startRequest.headerValue("content-type")).toBe("application/json");
  expect(startRequest.postDataJSON()).toEqual({ return_to: "/acme/storefront/alerts" });

  const landing = await redirect;
  expect(landing.pathname).toBe("/login/github/confirm");
  const fragment = new URLSearchParams(landing.hash.slice(1));
  const code = fragment.get("code") ?? "";
  expect(code, "the callback puts the code in the fragment").not.toBe("");
  expect(landing.search).toBe("");

  await expect(page).toHaveURL("/acme/storefront/alerts");
  await expect(page.getByRole("heading", { name: "Alerts", level: 1 })).toBeVisible();
  await expect(page.getByText("Ada Lovelace")).toBeVisible();

  expect(confirms.map((r) => [r.method(), r.postDataJSON()])).toEqual([["POST", { code, state: fragment.get("state") }]]);
  const addresses = await page.evaluate(() => (window as unknown as { addressesAtConfirm: string[] }).addressesAtConfirm);
  expect(addresses, "the fragment is gone when the confirm is sent").toEqual([new URL("/login/github/confirm", landing).href]);

  const storage = await page.evaluate(() => JSON.stringify([{ ...localStorage }, { ...sessionStorage }]));
  expect(storage, "the code is not stored").not.toContain(code);
  expect(logs.filter((line) => line.includes(code)), "the code is not logged").toEqual([]);

  const setsCookie = async (r: Response) => (await r.headerValue("set-cookie")) !== null;
  const apiResponses = responses.filter((r) => new URL(r.url()).pathname.startsWith("/v1/"));
  const confirmResponse = apiResponses.find(pathIs(CONFIRM));
  expect(confirmResponse && (await setsCookie(confirmResponse)), "the confirm POST sets the session cookie").toBe(true);
  const changingGets: string[] = [];
  for (const r of apiResponses) {
    if (r.request().method() === "GET" && (await setsCookie(r))) changingGets.push(new URL(r.url()).pathname);
  }
  expect(changingGets, "no GET sets a cookie").toEqual([]);
});

test("a GitHub sign-in works once, and a replay shows the API's message and its fix", async ({ page }) => {
  const redirect = callbackRedirect(page);
  await signInWithGitHub(page, "/acme/storefront/alerts");
  const landing = await redirect;

  await page.goto(landing.href);
  await expect(page.getByRole("heading", { name: "Bind could not sign you in" })).toBeVisible();
  await expect(page.getByRole("alert")).toContainText("This GitHub sign-in has expired or was already used.");
  await expect(page.getByRole("alert")).toContainText("Start again from the sign-in page.");
  await expect(page).toHaveURL("/login/github/confirm");
});

test("a GitHub sign-in opened in another browser is refused there, and still completes where it started", async ({ page, browser }) => {
  let landing: URL | null = null;
  await page.route((url) => url.pathname === "/__fixture/github/authorize", async (route) => {
    const toCallback = await route.fetch({ maxRedirects: 0 });
    const callback = new URL(toCallback.headers().location ?? "", route.request().url());
    const toConfirm = await route.fetch({ url: callback.href, maxRedirects: 0 });
    landing = new URL(toConfirm.headers().location ?? "", callback);
    await route.abort();
  });
  await page.goto("/acme/payments/logs");
  await page.getByRole("button", { name: "Continue with GitHub" }).click();
  await expect.poll(() => landing?.href ?? "", { message: "the callback redirected" }).not.toBe("");
  const confirmUrl = landing!.href;

  const elsewhere = await browser.newContext();
  const stranger = await elsewhere.newPage();
  await stranger.goto(confirmUrl);
  await expect(stranger.getByRole("alert")).toContainText("This GitHub sign-in was started in another browser.");
  await expect(stranger).toHaveURL(new URL("/login/github/confirm", confirmUrl).href);
  await elsewhere.close();

  await page.goto(confirmUrl);
  await expect(page).toHaveURL("/acme/payments/logs");
  await expect(page.getByRole("heading", { name: "Logs", level: 1 })).toBeVisible();
});

test("coming back from GitHub without a code says sign-in did not finish, and confirms nothing", async ({ page }) => {
  const confirms: Request[] = [];
  page.on("request", (r) => pathIs(CONFIRM)(r) && confirms.push(r));
  await page.goto("/login/github/confirm#error=access_denied&state=abc");
  await expect(page.getByRole("heading", { name: "GitHub sign-in did not finish" })).toBeVisible();
  await expect(page).toHaveURL("/login/github/confirm");
  await page.getByRole("link", { name: "Back to sign in" }).click();
  await expect(page).toHaveURL("/login");
  expect(confirms).toEqual([]);
});

test("a start that names a page other than GitHub's stays on the sign-in page and says so", async ({ page }) => {
  await page.route(`**${START}`, (route) =>
    route.fulfill({ json: { authorization_url: "https://github.com.evil.example/login/oauth/authorize?state=x" } }),
  );
  await page.goto("/login");
  await page.getByRole("button", { name: "Continue with GitHub" }).click();
  await expect(page.getByRole("alert")).toContainText("Bind could not open GitHub sign-in.");
  await expect(page).toHaveURL("/login");
  await expect(page.getByRole("button", { name: "Continue with GitHub" })).toBeEnabled();
});

test("a refused start shows the API's message and its fix", async ({ page }) => {
  await page.route(`**${START}`, (route) =>
    route.fulfill({
      status: 429,
      json: { error: { code: "rate_limited", message: "Too many sign-in attempts from this address.", fix: "Wait ten minutes, or use an email link." } },
    }),
  );
  await page.goto("/login");
  await page.getByRole("button", { name: "Continue with GitHub" }).click();
  await expect(page.getByRole("alert")).toContainText("Too many sign-in attempts from this address.");
  await expect(page.getByRole("alert")).toContainText("Wait ten minutes, or use an email link.");
});

test("the button works again when the browser restores the sign-in page from its cache", async ({ page }) => {
  await page.route(`**${START}`, () => {});
  await page.goto("/login");
  await page.getByRole("button", { name: "Continue with GitHub" }).click();
  await expect(page.getByRole("button", { name: "Opening GitHub…" })).toBeDisabled();
  await page.evaluate(() => dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true })));
  await expect(page.getByRole("button", { name: "Continue with GitHub" })).toBeEnabled();
});

test("a confirm that gets no answer says to start again", async ({ page }) => {
  await page.route(`**${CONFIRM}`, (route) => route.abort());
  await page.goto("/login");
  await page.getByRole("button", { name: "Continue with GitHub" }).click();
  await expect(page.getByRole("heading", { name: "Bind could not finish signing you in" })).toBeVisible();
  await expect(page).toHaveURL("/login/github/confirm");
  await page.getByRole("link", { name: "Back to sign in" }).click();
  await expect(page.getByRole("button", { name: "Continue with GitHub" })).toBeEnabled();
});
