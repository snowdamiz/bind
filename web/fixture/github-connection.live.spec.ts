import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test } from "@playwright/test";
import * as v from "valibot";
import { build, preview } from "vite";

const Fixture = v.object({
  work: v.string(),
  origin: v.string(),
  http: v.string(),
  token: v.string(),
  project: v.string(),
  slug: v.string(),
  installation: v.string(),
  code: v.string(),
  selected: v.string(),
  unselected: v.string(),
});

test("connects through the native callback and persists the selected repository", async ({ page, context }) => {
  const raw = process.env.BIND_GITHUB_CONNECT_BROWSER;
  if (!raw) throw new Error("Start this gate with services/api/tests/verify_github_connect.py --browser.");
  const fixture = v.parse(Fixture, JSON.parse(raw));
  const address = new URL(fixture.origin);
  const buildOptions = { outDir: join(fixture.work, "web") };
  const [cert, key] = await Promise.all([
    readFile(join(fixture.work, "browser.crt")),
    readFile(join(fixture.work, "browser.key")),
  ]);
  await build({ mode: "production", logLevel: "error", build: buildOptions });
  const server = await preview({
    mode: "production", build: buildOptions,
    preview: {
      host: address.hostname, port: Number(address.port), strictPort: true, https: { cert, key },
      proxy: { "/v1/": { target: fixture.http, changeOrigin: false } },
    },
  });

  const callbackPath = "/v1/github/connect/callback";
  const pickerPath = `/v1/projects/${fixture.project}/github/repositories`;
  const onboarding = `/first/${fixture.slug}/onboarding`;
  const picker = `${fixture.origin}${onboarding}/repo?installation_id=${fixture.installation}`;
  let installs = 0;
  try {
    await context.addCookies([{
      name: "__Host-bind_session", value: fixture.token, url: fixture.origin,
      httpOnly: true, secure: true, sameSite: "Lax",
    }]);
    await context.route((url) => url.origin !== fixture.origin, async (route) => {
      const request = route.request();
      const url = new URL(request.url());
      if (url.origin !== "https://github.com" || url.pathname !== "/apps/bind-disposable/installations/new") {
        await route.abort();
        throw new Error(`Unexpected external request to ${url.origin}${url.pathname}`);
      }
      expect(request.isNavigationRequest()).toBe(true);
      const state = url.searchParams.get("state") ?? "";
      expect(state).toMatch(/^[0-9a-f]{64}$/);
      installs += 1;
      const callback = new URL(callbackPath, fixture.origin);
      callback.search = new URLSearchParams({ state, installation_id: fixture.installation, code: fixture.code }).toString();
      await route.fulfill({
        contentType: "text/html",
        body: `<!doctype html><meta http-equiv="refresh" content="0; url=${callback.href.replaceAll("&", "&amp;")}">`,
      });
    });

    await page.goto(`${fixture.origin}${onboarding}/repo`);
    await expect(page.getByRole("heading", { name: "Connect GitHub", exact: true })).toBeFocused();
    const callbackResponse = page.waitForResponse((response) =>
      response.url().startsWith(fixture.origin + callbackPath + "?"));
    await page.getByRole("button", { name: "Connect GitHub", exact: true }).press("Enter");
    expect((await callbackResponse).status()).toBe(303);
    await expect(page).toHaveURL(picker);
    expect(installs).toBe(1);

    const group = page.getByRole("group", { name: "Choose repositories to link" });
    const selected = group.getByRole("checkbox", {
      name: new RegExp(`team/private-sales ID ${fixture.selected}.*refs/heads/release.*Private`),
    });
    const unselected = group.getByRole("checkbox", {
      name: new RegExp(`team/orders ID ${fixture.unselected}.*refs/heads/main.*Public`),
    });
    await expect(group.getByRole("checkbox")).toHaveCount(2);
    await expect(selected).not.toBeChecked();
    await selected.press("Space");
    await expect(selected).toBeChecked();
    const linkResponse = page.waitForResponse((response) =>
      response.url() === fixture.origin + pickerPath && response.request().method() === "POST");
    await page.getByRole("button", { name: "Link selected repositories" }).press("Enter");
    const linked = await linkResponse;
    expect(linked.status()).toBe(200);
    expect(linked.request().postDataJSON()).toEqual({
      installation_id: fixture.installation, repo_ids: [fixture.selected],
    });
    await expect(page.getByRole("status")).toHaveText("1 repository linked.");
    await expect(selected).toBeDisabled();
    await expect(unselected).not.toBeChecked();
    await expect(page.getByRole("link", { name: "Continue to SDK installation" }))
      .toHaveAttribute("href", `${onboarding}/install`);

    await page.reload();
    await expect(selected).toBeChecked();
    await expect(selected).toBeDisabled();
    await expect(unselected).not.toBeChecked();
    expect(installs).toBe(1);
  } finally {
    await page.close();
    await server.close();
  }
});
