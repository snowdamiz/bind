import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test } from "@playwright/test";
import * as v from "valibot";
import { build, preview } from "vite";

const Frame = v.looseObject({ kind: v.string() });
const Read = v.object({
  binding: v.string(), compiled_sql: v.string(), duration_ms: v.number(),
  rows: v.array(v.record(v.string(), v.unknown())),
});
const Detail = v.object({
  kind: v.literal("preview"), result_id: v.string(), preview_id: v.string(),
  item: v.looseObject({ title: v.string() }),
  data: v.object({ fits_dashboard_limits: v.boolean(), results: v.tuple([Read]) }),
});
const Config = v.object({
  work: v.string(), origin: v.string(), cookie: v.string(), user: v.string(), project: v.string(),
  thread: v.string(), request: v.string(), http: v.string(), ws: v.string(),
  details: v.tuple([Detail, Detail, Detail]), transcript: v.array(Frame),
});

test("renders and inspects frozen ledger evidence across native replay and reload", async ({ page, context }) => {
  const raw = process.env.BIND_CHAT_PREVIEW_BROWSER;
  if (!raw) throw new Error("Start the browser gate with services/api/chat/tests/verify_preview_browser.py.");
  const fixture = v.parse(Config, JSON.parse(raw));
  const [series, scalar, expired] = fixture.details;
  const address = new URL(fixture.origin);
  const outDir = join(fixture.work, "web");
  const [cert, key] = await Promise.all([
    readFile(join(fixture.work, "browser.crt")),
    readFile(join(fixture.work, "browser.key")),
  ]);
  const socketPath = `/v1/ws/chat/${fixture.project}`;
  const resultPath = `/v1/projects/${fixture.project}/chat/threads/${fixture.thread}/results/`;
  const buildOptions = { outDir };
  await build({ mode: "production", logLevel: "error", build: buildOptions });
  const server = await preview({
    mode: "production", build: buildOptions,
    preview: {
      host: address.hostname, port: Number(address.port), strictPort: true, https: { cert, key },
      proxy: {
        [`^${socketPath}$`]: { target: fixture.ws, ws: true, changeOrigin: false },
        "/v1/": { target: fixture.http, changeOrigin: false },
      },
    },
  });

  const sent: v.InferOutput<typeof Frame>[] = [];
  const received: v.InferOutput<typeof Frame>[] = [];
  const socketUrls: string[] = [];
  const reads: string[] = [];
  page.on("request", (request) => {
    const path = new URL(request.url()).pathname;
    if (path.includes("/results/") || path.includes("/dashboard/query")
      || (path.startsWith("/v1/") && request.method() !== "GET")) {
      reads.push(`${request.method()} ${path}`);
    }
  });
  page.on("websocket", (socket) => {
    socketUrls.push(socket.url());
    socket.on("framesent", ({ payload }) => sent.push(v.parse(Frame, JSON.parse(payload.toString()))));
    socket.on("framereceived", ({ payload }) => received.push(v.parse(Frame, JSON.parse(payload.toString()))));
  });
  const paths = fixture.details.map(({ result_id, preview_id }) => `${resultPath}${result_id}/previews/${preview_id}`);
  const chart = page.getByRole("img", { name: series.item.title });
  const metric = page.getByRole("article", { name: scalar.item.title });

  const checkReplay = async (navigate: () => Promise<unknown>) => {
    reads.length = 0;
    socketUrls.length = 0;
    sent.length = 0;
    received.length = 0;
    const responses = paths.map((path) => page.waitForResponse((response) =>
      response.url() === fixture.origin + path && response.request().method() === "GET"));
    await navigate();
    for (const [index, response] of (await Promise.all(responses)).entries()) {
      expect(response.headers()["cache-control"]).toBe("no-store");
      const detail = fixture.details[index];
      if (detail === expired) {
        expect(response.status()).toBe(404);
      } else {
        expect(response.status()).toBe(200);
        expect(await response.json()).toEqual(detail);
      }
    }
    const head = fixture.transcript.length;
    await expect.poll(() => received.length).toBe(head + 1);
    expect(socketUrls).toEqual([`wss://${address.host}${socketPath}`]);
    const resume = sent[0];
    expect(resume).toEqual({ kind: "resume", seq: expect.any(Number), thread_id: fixture.thread, after_seq: 0 });
    expect(sent).toHaveLength(1);
    expect(received).toEqual([
      ...fixture.transcript.map((frame, index) => ({
        ...frame, seq: index + 1, reply_to: resume?.seq, thread_id: fixture.thread, request_id: fixture.request,
      })),
      { kind: "status", status: "replayed", seq: 0, reply_to: resume?.seq, thread_id: fixture.thread,
        head_seq: head, next_seq: head, has_more: false },
    ]);
    await expect(page.getByRole("heading", { name: "Chat", exact: true })).toBeVisible();
    await expect(chart.locator("svg")).toBeVisible();
    await expect(chart).toHaveAttribute("aria-description", /revenue · checkout: latest \$36\.00 \(range \$12\.00 to \$36\.00\)/);
    await expect(metric).toContainText("$9,007,199,254,740,993.00");
    await expect(page.getByText("This result is unavailable.", { exact: true })).toHaveCount(1);
    await expect(page.getByText(expired.item.title)).toHaveCount(0);
  };

  const inspect = async ({ item, data }: v.InferOutput<typeof Detail>, kind: string, sampleText: string, values: string[]) => {
    await page.getByRole("button", { name: `Inspect ${item.title}`, exact: true }).click();
    const drawer = page.getByRole("dialog", { name: `Inspect: ${item.title}` });
    const query = drawer.getByRole("figure", { name: /Query IR/ });
    await expect(query).toContainText(`"${kind}"`);
    await expect(query).toContainText("fld_CheckoutAmount");
    await expect(query).toContainText("from_ns");
    await expect(drawer.getByText("Pinned", { exact: true })).toBeVisible();
    const [read] = data.results;
    await expect(drawer.getByText(read.compiled_sql, { exact: true })).toBeVisible();
    await expect(drawer.getByText(`${read.duration_ms} ms`, { exact: true })).toBeVisible();
    await expect(drawer.getByText(sampleText, { exact: true })).toBeVisible();
    const table = drawer.getByRole("region", { name: "Sample rows table" }).getByRole("table");
    for (const value of values) await expect(table.getByRole("cell", { name: value, exact: true })).toBeVisible();
    await page.keyboard.press("Escape");
    await expect(drawer).toBeHidden();
  };

  try {
    const [name, value] = fixture.cookie.split("=", 2);
    if (!name || !value) throw new Error("Expected an app session cookie.");
    await context.addCookies([{ name, value, url: fixture.origin, httpOnly: true, secure: true, sameSite: "Lax" }]);
    await page.addInitScript(({ origin, user, project, thread }) => {
      if (location.origin !== origin || sessionStorage.getItem("bind-preview-fixture")) return;
      sessionStorage.setItem(`bind.chat:${JSON.stringify([user, project])}`, JSON.stringify({ threadId: thread, pending: null }));
      sessionStorage.setItem("bind-preview-fixture", "seeded");
    }, fixture);

    for (const navigate of [
      () => page.goto(`${fixture.origin}/acme/payments/chat`),
      () => page.reload(),
    ]) {
      await checkReplay(navigate);
      await inspect(series, "series", "2 sampled of 2 rows", ["12", "36"]);
      await inspect(scalar, "scalar", "1 sampled of 1 row", ["9007199254740993", "1"]);
      expect(reads.sort()).toEqual(paths.map((path) => `GET ${path}`).sort());
    }
  } finally {
    await page.close();
    await server.close();
  }
});
