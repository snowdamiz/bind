import { execFile } from "node:child_process";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { addAbortSignal, type Duplex } from "node:stream";
import { promisify } from "node:util";
import { expect, test } from "@playwright/test";
import * as v from "valibot";
import { build, preview } from "vite";

const Config = v.object({
  work: v.string(), origin: v.string(), cookie: v.string(), user: v.string(), project: v.string(),
  thread: v.string(), request: v.string(), action: v.string(), title: v.string(), target: v.string(),
  question: v.string(), answer: v.string(), http: v.string(), ws: v.string(), psql: v.string(),
  database: v.string(), dropAck: v.boolean(),
});
const WireFrame = v.looseObject({ kind: v.string(), seq: v.number() });
type WireFrame = v.InferOutput<typeof WireFrame>;

const exec = promisify(execFile);

async function dropNextReply({ upstream, client }: { upstream: Duplex; client: Duplex }) {
  upstream.unpipe(client);
  let bytes = Buffer.alloc(0);
  try {
    const stream = addAbortSignal(AbortSignal.timeout(8_000), upstream);
    for await (const chunk of stream.iterator({ destroyOnReturn: false })) {
      bytes = Buffer.concat([bytes, chunk]);
      if (bytes.length < 2) continue;
      // The strict listener sends an unmasked, uncompressed, final text frame.
      const length = bytes.readUInt8(1);
      if (bytes.readUInt8(0) !== 0x81 || length > 126) throw new Error("Expected a short server text frame.");
      const offset = length === 126 ? 4 : 2;
      if (bytes.length < offset) continue;
      const size = offset === 4 ? bytes.readUInt16BE(2) : length;
      if (bytes.length < offset + size) continue;
      return v.parse(WireFrame, JSON.parse(bytes.toString("utf8", offset, offset + size)));
    }
    throw new Error("Chat socket closed before the reply reached the proxy.");
  } finally {
    client.destroy();
    upstream.destroy();
  }
}

test("reviews a durable action and saves it by keyboard through the native API", async ({ page, context }) => {
  const raw = process.env.BIND_CHAT_BROWSER;
  if (!raw) throw new Error("Start the browser gate with services/api/chat/tests/verify_confirmation_browser.py.");
  const fixture = v.parse(Config, JSON.parse(raw));
  const address = new URL(fixture.origin);
  const outDir = join(fixture.work, "web");
  const [cert, key] = await Promise.all([
    readFile(join(fixture.work, "browser.crt")),
    readFile(join(fixture.work, "browser.key")),
  ]);
  const socketPath = `/v1/ws/chat/${fixture.project}`;
  const actionUrl = `${fixture.origin}/v1/projects/${fixture.project}/chat/threads/${fixture.thread}/actions/${fixture.action}`;
  const buildOptions = { outDir };
  await build({ mode: "production", logLevel: "error", build: buildOptions });
  let chatConnection: { upstream: Duplex; client: Duplex } | undefined;
  const server = await preview({
    mode: "production",
    build: buildOptions,
    preview: {
      host: address.hostname, port: Number(address.port), strictPort: true, https: { cert, key },
      proxy: {
        [`^${socketPath}$`]: {
          target: fixture.ws, ws: true, changeOrigin: false,
          configure(proxy) {
            proxy.on("proxyReqWs", (request, _incoming, client) => {
              request.once("upgrade", (_response, upstream) => { chatConnection = { client, upstream }; });
            });
          },
        },
        "/v1/": { target: fixture.http, changeOrigin: false },
      },
    },
  });

  const sent: WireFrame[] = [];
  const received: WireFrame[] = [];
  const socketUrls: string[] = [];
  const order: string[] = [];
  page.on("request", (request) => {
    if (request.url() === actionUrl) order.push("review");
  });
  page.on("websocket", (socket) => {
    socketUrls.push(socket.url());
    socket.on("framesent", ({ payload }) => sent.push(v.parse(WireFrame, JSON.parse(payload.toString()))));
    socket.on("framereceived", ({ payload }) => {
      const frame = v.parse(WireFrame, JSON.parse(payload.toString()));
      if (frame.kind === "action" && frame.seq === 3 && frame.action_id === fixture.action) order.push("offer");
      received.push(frame);
    });
  });
  const confirmations = () => sent.filter((frame) => frame.kind === "confirm");
  const review = () => page.waitForResponse((response) => response.url() === actionUrl && response.request().method() === "GET");
  const checkAppliedReview = async (response: Awaited<ReturnType<typeof review>>) => {
    expect(response.status()).toBe(200);
    expect(await response.json()).toEqual({
      action_id: fixture.action, status: "applied", kind: "save_item", target_id: fixture.target, version: "2",
    });
  };
  const appliedStatus = page.getByText("Applied at version 2.", { exact: true });
  const appliedButton = page.getByRole("button", { name: `Applied action for ${fixture.target}` });
  const census = async () => {
    const { stdout } = await exec(fixture.psql, ["-XqAtw", "-v", "ON_ERROR_STOP=1", fixture.database, "-c", `
      SELECT json_build_array(
        (SELECT head_revision FROM dashboards),
        (SELECT count(*) FROM dashboard_revisions),
        (SELECT count(*) FROM dashboard_changelog),
        (SELECT status FROM chat_pending_actions)
      )
    `], {
      env: { ...process.env, PGOPTIONS: "-c default_transaction_read_only=on" },
      timeout: 5_000,
    });
    return v.parse(v.tuple([v.number(), v.number(), v.number(), v.string()]), JSON.parse(stdout));
  };

  try {
    const [name, value] = fixture.cookie.split("=", 2);
    if (!name || !value) throw new Error("Expected an app session cookie.");
    await context.addCookies([{ name, value, url: fixture.origin, httpOnly: true, secure: true, sameSite: "Lax" }]);
    await page.addInitScript(({ origin, user, project, thread }) => {
      if (location.origin !== origin) return;
      const key = `bind.chat:${JSON.stringify([user, project])}`;
      if (sessionStorage.getItem("bind-confirmation-fixture")) return;
      sessionStorage.setItem(key, JSON.stringify({ threadId: thread, pending: null }));
      sessionStorage.setItem("bind-confirmation-fixture", "seeded");
    }, fixture);

    const pending = review();
    await page.goto(`${fixture.origin}/acme/payments/chat`);
    await expect(page.getByRole("heading", { name: "Chat", exact: true })).toBeVisible();
    await expect(page.getByText(fixture.question, { exact: true })).toBeVisible();
    await expect(page.getByText(fixture.answer, { exact: true })).toBeVisible();
    await expect(page.getByRole("button", { name: "Send", exact: true })).toBeEnabled();
    const pendingResponse = await pending;
    expect(pendingResponse.status()).toBe(200);
    expect(await pendingResponse.json()).toEqual({
      action_id: fixture.action, status: "pending", kind: "save_item", target_id: fixture.target, title: fixture.title,
    });
    expect(socketUrls).toEqual([`wss://${address.host}${socketPath}`]);
    const resume = sent[0];
    expect(resume).toMatchObject({ kind: "resume", thread_id: fixture.thread, after_seq: 0 });
    expect(received).toContainEqual({
      kind: "action", seq: 3, reply_to: resume?.seq, thread_id: fixture.thread,
      request_id: fixture.request, action_id: fixture.action,
    });
    expect(order).toEqual(["offer", "review"]);

    const offer = page.getByRole("button", { name: `Review action for ${fixture.title}` });
    const dialog = page.getByRole("dialog", { name: "Confirm action" });
    const cancel = dialog.getByRole("button", { name: "Cancel" });
    const confirm = dialog.getByRole("button", { name: "Confirm action" });
    await expect(offer).toBeEnabled();
    expect(await census()).toEqual([1, 1, 1, "pending"]);
    await offer.focus();
    await page.keyboard.press("Enter");
    await expect(dialog.getByRole("heading", { name: "Save dashboard item" })).toBeVisible();
    await expect(dialog.getByText(fixture.title, { exact: true })).toBeVisible();
    await expect(cancel).toBeFocused();
    expect(await census()).toEqual([1, 1, 1, "pending"]);
    await page.keyboard.press("Enter");
    await expect(dialog).toBeHidden();
    await expect(offer).toBeFocused();
    expect(confirmations()).toEqual([]);
    expect(await census()).toEqual([1, 1, 1, "pending"]);

    await page.keyboard.press("Enter");
    await expect(cancel).toBeFocused();
    await confirm.focus();
    let withheld: WireFrame | undefined;
    if (fixture.dropAck) {
      if (!chatConnection) throw new Error("Expected the native chat upgrade at the preview proxy.");
      const recovered = review();
      [withheld] = await Promise.all([dropNextReply(chatConnection), page.keyboard.press("Enter")]);
      await checkAppliedReview(await recovered);
      expect(sent).toContainEqual(expect.objectContaining({ kind: "resume", thread_id: fixture.thread, after_seq: 5 }));
    } else {
      await page.keyboard.press("Enter");
    }
    await expect(appliedStatus).toBeVisible();
    await expect(appliedButton).toBeDisabled();
    const [command] = confirmations();
    expect(confirmations()).toEqual([
      { kind: "confirm", seq: command?.seq, thread_id: fixture.thread, action_id: fixture.action },
    ]);
    const receipt = {
      kind: "action", status: "applied", seq: 0, reply_to: command?.seq, thread_id: fixture.thread,
      action_id: fixture.action, action_kind: "save_item", target_id: fixture.target, version: "2",
    };
    if (fixture.dropAck) {
      expect(withheld).toEqual(receipt);
      expect(received).not.toContainEqual(receipt);
    } else {
      expect(received).toContainEqual(receipt);
    }
    expect(await census()).toEqual([2, 2, 2, "applied"]);

    const applied = review();
    await page.reload();
    await expect(page.getByText(fixture.answer, { exact: true })).toBeVisible();
    await expect(appliedStatus).toBeVisible();
    await expect(appliedButton).toBeDisabled();
    await checkAppliedReview(await applied);
    expect(order).toEqual(fixture.dropAck ? ["offer", "review", "review", "offer", "review"] : ["offer", "review", "offer", "review"]);
    expect(confirmations()).toHaveLength(1);
    expect(await census()).toEqual([2, 2, 2, "applied"]);
  } finally {
    await page.close();
    await server.close();
  }
});
