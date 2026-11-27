import { mkdtemp, rm } from "node:fs/promises";
import type { IncomingMessage, ServerResponse } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import AxeBuilder from "@axe-core/playwright";
import { expect, test as base, type Page } from "@playwright/test";
import * as v from "valibot";
import { build, preview } from "vite";

const settingsPath = "/acme/storefront/settings";
const modelProcessingPath = "/v1/projects/42/settings/model-processing";
const csrf = "model-processing-fixture-csrf";
const initialRevision = "9007199254740993";
type Role = "owner" | "admin" | "member" | "viewer";
const Write = v.strictObject({ enabled: v.boolean(), expected_revision: v.string() });

const test = base.extend<{ settings: (role: Role) => ReturnType<typeof settingsFixture> }, { buildDir: string }>({
  buildDir: [async ({}, use) => {
    const path = await mkdtemp(join(tmpdir(), "bind-model-processing-"));
    try {
      await build({ logLevel: "error", build: { outDir: path } });
      await use(path);
    } finally {
      await rm(path, { recursive: true, force: true });
    }
  }, { scope: "worker" }],
  settings: async ({ page, buildDir }, use) => {
    let fixture: Awaited<ReturnType<typeof settingsFixture>> | undefined;
    try {
      await use(async (role) => {
        fixture = await settingsFixture({ page, role, buildDir });
        return fixture;
      });
    } finally {
      await fixture?.close();
    }
  },
});

function reply(response: ServerResponse, status: number, body: unknown) {
  response.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store" });
  response.end(JSON.stringify(body));
}

async function settingsFixture({ page, role, buildDir }: { page: Page; role: Role; buildDir: string }) {
  const canEdit = role === "owner" || role === "admin";
  const cookie = `bind_fixture_session=${role}`;
  const writes: v.InferOutput<typeof Write>[] = [];
  let setting = { enabled: true, revision: initialRevision, can_edit: canEdit };
  let readCount = 0;
  let failNextRead = false;
  let responseRevision: unknown = setting.revision;

  function update(enabled: boolean) {
    setting = { ...setting, enabled, revision: String(BigInt(setting.revision) + 1n) };
    responseRevision = setting.revision;
  }

  async function handle(request: IncomingMessage, response: ServerResponse) {
    if (request.headers.cookie !== cookie) {
      return reply(response, 401, { error: { code: "sign_in_required", message: "Sign in to continue." } });
    }
    if (request.method === "GET") {
      if (request.url === "/v1/session") {
        return reply(response, 200, {
          user: { id: role, name: "Demo", email: `${role}@example.test` },
          orgs: [{ id: "org-acme", slug: "acme", name: "Acme",
            projects: [{ id: "42", slug: "storefront", name: "Storefront" }] }],
          csrf_token: csrf,
        });
      }
      if (request.url === "/v1/projects/42/settings/dashboard-autonomy") {
        return reply(response, 200, { mode: "automatic", version: "0", can_edit: canEdit });
      }
      if (request.url !== modelProcessingPath) {
        return reply(response, 404, { error: { code: "not_found", message: "Unknown API path." } });
      }
      readCount += 1;
      if (failNextRead) {
        failNextRead = false;
        return reply(response, 503, { error: { code: "unavailable", message: "Try again shortly." } });
      }
      return reply(response, 200, { ...setting, revision: responseRevision });
    }

    if (request.method !== "POST" || request.url !== modelProcessingPath) {
      return reply(response, 405, { error: { code: "method_not_allowed", message: "Unsupported request." } });
    }
    if (!canEdit || request.headers.origin !== `http://${request.headers.host}` || request.headers["x-csrf-token"] !== csrf) {
      return reply(response, 403, { error: { code: "forbidden", message: "The setting cannot be changed." } });
    }
    request.setEncoding("utf8");
    let payload = "";
    for await (const chunk of request) payload += chunk;
    const body = v.parse(Write, JSON.parse(payload));
    writes.push(body);
    if (body.expected_revision !== setting.revision) {
      return reply(response, 409, { error: { code: "conflict", message: "The setting changed." } });
    }
    if (body.enabled !== setting.enabled) update(body.enabled);
    return reply(response, 200, setting);
  }

  const server = await preview({
    build: { outDir: buildDir },
    preview: { host: "127.0.0.1", port: 0, strictPort: true },
    plugins: [{
      name: "model-processing-test-fixture",
      configurePreviewServer({ middlewares }) {
        middlewares.use((request, response, next) => {
          if (request.url?.startsWith("/v1/")) void handle(request, response).catch(next);
          else next();
        });
      },
    }],
  });

  return {
    close: () => server.close(),
    async open() {
      const address = server.httpServer.address();
      if (!address || typeof address === "string") throw new Error("Expected a loopback test server.");
      const url = `http://127.0.0.1:${address.port}`;
      await page.context().addCookies([{ name: "bind_fixture_session", value: role, url, httpOnly: true }]);
      await page.goto(`${url}${settingsPath}`);
    },
    update,
    writes,
    reads: () => readCount,
    failRead: () => { failNextRead = true; },
    setResponseRevision: (revision: unknown) => { responseRevision = revision; },
    model: page.getByRole("region", { name: "Model processing" }),
    autonomy: page.getByRole("region", { name: "Dashboard agent autonomy" }),
  };
}

for (const role of ["owner", "admin"] satisfies readonly Role[]) {
  test(`${role} can disable and re-enable model processing`, async ({ page, settings }) => {
    const { model, open, reads, writes } = await settings(role);
    await open();

    const enabled = model.getByRole("radio", { name: "Enabled" });
    const disabled = model.getByRole("radio", { name: "Disabled" });
    const save = model.getByRole("button", { name: "Save model processing" });
    const saved = model.getByRole("status").filter({ hasText: "Model processing saved" });
    await expect(enabled).toBeChecked();
    await expect(save).toBeDisabled();
    await expect(model.getByRole("group", { name: "Allow new model requests?" })).toHaveAccessibleDescription(
      "This setting applies to dashboard generation, chat, and other model requests. Turning it off stops new model requests. Requests already admitted can finish.",
    );
    await disabled.focus();
    await page.keyboard.press("Space");
    await expect(disabled).toBeChecked();
    await save.press("Enter");
    await expect(saved).toBeVisible();
    expect(writes).toEqual([{ enabled: false, expected_revision: initialRevision }]);
    expect(reads()).toBe(1);

    await page.reload();
    await expect(disabled).toBeChecked();
    await enabled.check();
    await save.click();
    await expect(saved).toBeVisible();
    expect(writes).toEqual([
      { enabled: false, expected_revision: initialRevision },
      { enabled: true, expected_revision: "9007199254740994" },
    ]);
    await page.reload();
    await expect(enabled).toBeChecked();
    expect(reads()).toBe(3);

    if (role === "owner") {
      const { violations } = await new AxeBuilder({ page }).include('[aria-labelledby="model-processing-title"]').analyze();
      expect(violations.map(({ id }) => id)).toEqual([]);
    }
  });
}

for (const role of ["member", "viewer"] satisfies readonly Role[]) {
  test(`${role} sees the stored setting in read-only mode`, async ({ settings }) => {
    const { model, open, update, writes } = await settings(role);
    if (role === "viewer") update(false);
    await open();

    await expect(model).toContainText(`Model processing is ${role === "viewer" ? "disabled" : "enabled"}.`);
    await expect(model).toContainText("Project owners and admins can change this setting.");
    await expect(model.getByRole("radio")).toHaveCount(0);
    await expect(model.getByRole("button")).toHaveCount(0);
    expect(writes).toEqual([]);
  });
}

test("a conflict reloads the current setting and lets the user save with its revision", async ({ settings }) => {
  const { autonomy, model, open, reads, update, writes } = await settings("owner");
  await open();
  const suggestOnly = autonomy.getByRole("radio", { name: "Suggest only" });
  await suggestOnly.check();

  const disabled = model.getByRole("radio", { name: "Disabled" });
  const save = model.getByRole("button", { name: "Save model processing" });
  await expect(model.getByRole("radio", { name: "Enabled" })).toBeChecked();
  update(false);
  await disabled.check();
  await save.click();
  const conflict = model.getByRole("status").filter({ hasText: "Model processing changed" });
  await expect(conflict).toContainText("To try again, select the option you want and save.");
  await expect(disabled).toBeChecked();
  await expect(save).toBeDisabled();
  await expect(suggestOnly).toBeChecked();
  await expect(autonomy.getByRole("button", { name: "Save autonomy setting" })).toBeEnabled();
  expect(writes).toEqual([{ enabled: false, expected_revision: initialRevision }]);
  expect(reads()).toBe(2);

  await model.getByRole("radio", { name: "Enabled" }).check();
  await save.click();
  await expect(model.getByText("Model processing saved")).toBeVisible();
  await expect(conflict).toHaveCount(0);
  expect(writes).toEqual([
    { enabled: false, expected_revision: initialRevision },
    { enabled: true, expected_revision: "9007199254740994" },
  ]);
});

test("a failed conflict refresh offers a safe retry", async ({ settings }) => {
  const { model, open, update, failRead, writes } = await settings("owner");
  await open();
  const disabled = model.getByRole("radio", { name: "Disabled" });
  await disabled.check();
  update(false);
  failRead();
  const save = model.getByRole("button", { name: "Save model processing" });
  await save.click();

  await expect(model.getByRole("alert")).toContainText("Try again shortly.");
  await expect(save).toHaveCount(0);
  await model.getByRole("button", { name: "Try again" }).click();
  await expect(disabled).toBeChecked();
  await expect(save).toBeDisabled();
  expect(writes).toEqual([{ enabled: false, expected_revision: initialRevision }]);
});

test("rejects invalid revision text without blocking dashboard autonomy", async ({ settings }) => {
  const { autonomy, model, open, setResponseRevision } = await settings("owner");
  setResponseRevision("01");
  await open();

  const tryAgain = model.getByRole("button", { name: "Try again" });
  const alert = model.getByRole("alert");
  await expect(alert).toContainText("must be a decimal string");
  await expect(autonomy.getByRole("radio", { name: "Automatic" })).toBeChecked();
  setResponseRevision("9223372036854775808");
  await tryAgain.click();
  await expect(alert).toContainText("must fit in a model-processing revision");
  setResponseRevision("9223372036854775807");
  await tryAgain.click();
  await expect(model.getByRole("radio", { name: "Enabled" })).toBeChecked();
});
