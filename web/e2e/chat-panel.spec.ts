import AxeBuilder from "@axe-core/playwright";
import { expect, test, type Page, type WebSocketRoute } from "@playwright/test";
import { signInWithGitHub } from "./helpers.ts";

const socketPath = "**/v1/ws/chat/*";
const threadId = "00000000-0000-4000-8000-000000000001";
const anotherThread = "00000000-0000-4000-8000-000000000002";
const foreignRequest = "00000000-0000-4000-8000-000000000003";
const actionId = "00000000-0000-4000-8000-000000000004";
const previewId = "00000000-0000-4000-8000-000000000005";

type Frame = Record<string, unknown>;

function send(socket: WebSocketRoute, frame: Frame) {
  socket.send(JSON.stringify(frame));
}

function listen(socket: WebSocketRoute, receive: (command: Frame) => void) {
  socket.onMessage((raw) => {
    expect(typeof raw).toBe("string");
    receive(JSON.parse(String(raw)));
  });
}

function receipt(request: Frame, first: number): Frame[] {
  const fields = { thread_id: threadId, request_id: request.request_id };
  return [
    { ...fields, kind: "status", status: "stored", seq: first, text: request.text },
    { ...fields, kind: "done", outcome: "stored", seq: first + 1 },
  ];
}

function replayPage(socket: WebSocketRoute, command: Frame, history: readonly Frame[]) {
  expect(command).toEqual({ kind: "resume", seq: expect.any(Number), thread_id: threadId, after_seq: expect.any(Number) });
  const after = Number(command.after_seq);
  const page = history.slice(after, after + 32);
  for (const frame of page) send(socket, { ...frame, reply_to: command.seq });
  const next = after + page.length;
  send(socket, {
    kind: "status", status: "replayed", seq: 0, reply_to: command.seq, thread_id: threadId,
    next_seq: next, head_seq: history.length, has_more: next < history.length,
  });
}

const questionBox = (page: Page) => page.getByRole("textbox", { name: "Ask about this project" });
const sendButton = (page: Page) => page.getByRole("button", { name: "Send", exact: true });

test("authenticated chat retries the exact ask and fills receipt gaps across reconnect and reload (T7.1 socket stub)", async ({ page }) => {
  const asks: Frame[] = [];
  const cursors: unknown[] = [];
  const history: Frame[] = [];
  let firstReceiptSocket: WebSocketRoute | undefined;

  await page.routeWebSocket(socketPath, (socket) => listen(socket, (command) => {
    if (command.kind === "resume") {
      cursors.push(command.after_seq);
      replayPage(socket, command, history);
      return;
    }

    expect(command.kind).toBe("ask");
    asks.push(command);
    if (asks.length === 1) {
      history.push(...receipt(command, 1));
      void socket.close({ code: 1012, reason: "reply lost after commit" });
    } else if (asks.length === 2) {
      send(socket, { ...history[0], request_id: foreignRequest, thread_id: anotherThread, text: "Wrong request", reply_to: command.seq });
      send(socket, { ...history[0], reply_to: command.seq });
      firstReceiptSocket = socket;
    } else {
      for (let index = 0; index < 16; index++) {
        const id = `10000000-0000-4000-8000-${String(index).padStart(12, "0")}`;
        history.push(...receipt({ request_id: id, text: `Other connection question ${index + 1}` }, history.length + 1));
      }
      const last = receipt(command, history.length + 1);
      history.push(...last);
      for (const frame of last) send(socket, { ...frame, reply_to: command.seq });
      send(socket, { kind: "text", text: "Wrong thread answer", seq: history.length + 1,
        thread_id: anotherThread, request_id: command.request_id, reply_to: command.seq });
    }
  }));

  await signInWithGitHub(page, "/acme/storefront/dashboards");
  await page.getByRole("link", { name: "Chat" }).click();
  await expect(page).toHaveURL("/acme/storefront/chat");
  await expect(page.getByRole("heading", { name: "Chat", exact: true })).toBeVisible();

  const question = "  What changed overnight?  ";
  await questionBox(page).fill(question);
  await sendButton(page).click();
  await expect(page.getByText(question.trim(), { exact: true })).toBeVisible();
  await expect(page.getByText("Wrong request")).toHaveCount(0);
  expect(asks).toEqual([
    { kind: "ask", seq: 1, thread_id: null, request_id: expect.stringMatching(/^[0-9a-f-]{36}$/), text: question },
    { kind: "ask", seq: 2, thread_id: null, request_id: asks[0]?.request_id, text: question },
  ]);
  expect(firstReceiptSocket).toBeDefined();
  await firstReceiptSocket?.close({ code: 1012, reason: "interrupted after the stored frame" });
  await expect(sendButton(page)).toBeEnabled();
  expect(cursors).toEqual([1]);

  await questionBox(page).fill("Show checkout errors.");
  await sendButton(page).click();
  await expect(page.getByText("Other connection question 16", { exact: true })).toBeVisible();
  await expect(sendButton(page)).toBeEnabled();
  expect(cursors).toEqual([1, 2, 34]);
  expect(asks[2]).toEqual({
    kind: "ask", seq: 4, thread_id: threadId, request_id: expect.stringMatching(/^[0-9a-f-]{36}$/),
    text: "Show checkout errors.",
  });
  expect(asks[2]?.request_id).not.toBe(asks[0]?.request_id);
  await expect(page.getByRole("list", { name: "Conversation, newest question first" }).getByRole("listitem")).toHaveCount(18);
  await expect(page.getByRole("log", { name: "Answer text" })).toHaveCount(0);

  await page.reload();
  await expect(sendButton(page)).toBeEnabled();
  expect(cursors).toEqual([1, 2, 34, 0, 32]);
  expect(asks).toHaveLength(3);
  await expect(page.getByRole("list", { name: "Conversation, newest question first" }).getByRole("listitem")).toHaveCount(18);
  await expect(page.getByText("Show checkout errors.", { exact: true })).toHaveCount(1);
  await expect(page.getByText("Wrong thread answer")).toHaveCount(0);

  await page.getByRole("button", { name: /switch project/ }).click();
  await page.getByRole("link", { name: "Payments API" }).click();
  await expect(page).toHaveURL("/acme/payments/chat");
  await expect(sendButton(page)).toBeEnabled();
  await expect(page.getByText("Show checkout errors.", { exact: true })).toHaveCount(0);
  expect(cursors).toEqual([1, 2, 34, 0, 32]);
});

test("the app restores native terminal outcomes and masks content across a replay page boundary", async ({ page }) => {
  const question = "What happened to checkout?";
  const history: Frame[] = [];
  const cursors: unknown[] = [];
  let asks = 0;

  function append(requestId: unknown, payload: Frame) {
    history.push({ ...payload, thread_id: threadId, request_id: requestId, seq: history.length + 1 });
  }

  await page.routeWebSocket(socketPath, (socket) => listen(socket, (command) => {
    if (command.kind === "resume") {
      cursors.push(command.after_seq);
      replayPage(socket, command, history);
      return;
    }

    expect(command.kind).toBe("ask");
    asks++;
    const requestId = command.request_id;
    send(socket, {
      kind: "done", outcome: "failed", seq: 1, thread_id: anotherThread, request_id: requestId, reply_to: command.seq,
    });
    history.push(...receipt(command, 1));
    append(requestId, { kind: "text", text: "Check" });
    append(requestId, { kind: "text", text: "out recovered." });
    append(requestId, { kind: "done", outcome: "complete" });
    for (const frame of history) send(socket, { ...frame, reply_to: command.seq });
  }));

  await signInWithGitHub(page, "/acme/storefront/chat");
  await questionBox(page).fill(question);
  await sendButton(page).click();
  const answer = page.getByRole("log", { name: "Answer text" });
  await expect(answer).toHaveText("Checkout recovered.");
  await expect(sendButton(page)).toBeEnabled();

  for (let index = 0; index < 12; index++) {
    const id = `10000000-0000-4000-8000-${String(index).padStart(12, "0")}`;
    history.push(...receipt({ request_id: id, text: `Earlier question ${index + 1}` }, history.length + 1));
  }
  const expiring = "00000000-0000-4000-8000-000000000006";
  history.push(...receipt({ request_id: expiring, text: "Which records are pending?" }, history.length + 1));
  append(expiring, { kind: "text", text: "Visible on the first replay page. " }); // seq 32
  append(expiring, { kind: "status", status: "expired" }); // seq 33
  append(expiring, { kind: "done", outcome: "complete" });

  const timedOut = "00000000-0000-4000-8000-000000000007";
  history.push(...receipt({ request_id: timedOut, text: "How long did imports take?" }, history.length + 1));
  append(timedOut, { kind: "done", outcome: "failed", code: "turn_timeout" });
  const cancelled = "00000000-0000-4000-8000-000000000008";
  history.push(...receipt({ request_id: cancelled, text: "Which imports failed?" }, history.length + 1));
  append(cancelled, { kind: "done", outcome: "cancelled" });

  await page.reload();
  await expect(sendButton(page)).toBeEnabled();
  expect(cursors).toEqual([0, 32]);
  expect(asks).toBe(1);
  await expect(answer).toHaveText("Checkout recovered.");
  await expect(page.getByRole("listitem").filter({ hasText: "Which records are pending?" }))
    .toContainText("Answer content expired.");
  await expect(page.getByText("Visible on the first replay page.")).toHaveCount(0);
  await expect(page.getByRole("listitem").filter({ hasText: "How long did imports take?" }))
    .toContainText("The answer timed out.");
  await expect(page.getByRole("listitem").filter({ hasText: "Which imports failed?" }))
    .toContainText("Answer cancelled.");
});

test("native answer references drive the chart, Inspect and fixture Save across reload", async ({ page, browserName }) => {
  const title = "Errors by service";
  const sql = "SELECT service, count() AS errors FROM logs GROUP BY service";
  const question = "Which service had the most errors?";
  const history: Frame[] = [];
  const commands: Frame[] = [];
  let askSocket: WebSocketRoute | undefined;
  let answerContext: Frame = {};
  let lastSocket: WebSocketRoute | undefined;
  let fetches = 0;

  function publish(frame: Frame) {
    const next = { ...answerContext, ...frame, seq: history.length + 1 };
    history.push(next);
    if (!askSocket) throw new Error("No fixture socket for the ask");
    send(askSocket, next);
  }

  await page.route(`**/__fixture/chat/${threadId}/results/r1`, (route) => {
    fetches++;
    return route.fulfill({ json: {
      rows: [{ d0: "checkout", m0: 14 }, { d0: "payments", m0: 3 }],
      inspection: { sql, row_count: 2, cache_hit: false },
    } });
  });
  await page.routeWebSocket(socketPath, (socket) => {
    lastSocket = socket;
    listen(socket, (command) => {
      commands.push(command);
      if (command.kind === "resume") {
        replayPage(socket, command, history);
      } else if (command.kind === "ask") {
        askSocket = socket;
        answerContext = { reply_to: command.seq, request_id: command.request_id, thread_id: threadId };
        for (const frame of receipt(command, 1)) {
          history.push(frame);
          send(socket, { ...frame, reply_to: command.seq });
        }
      }
    });
  });

  await page.goto("/fixture/chat/index.html");
  const tab = browserName === "webkit" ? "Alt+Tab" : "Tab";
  await expect(sendButton(page)).toBeEnabled();
  await page.keyboard.press(tab);
  await expect(questionBox(page)).toBeFocused();
  await page.keyboard.type(question);
  await page.keyboard.press(tab);
  await expect(sendButton(page)).toBeFocused();
  await page.keyboard.press("Enter");
  await expect(page.getByText(question, { exact: true })).toBeVisible();
  expect(commands).toEqual([{ kind: "ask", seq: 1, thread_id: null, request_id: expect.any(String), text: question }]);

  publish({ kind: "result", result_id: "r1" });
  publish({ kind: "item", result_id: "r1", item_id: previewId });
  publish({ kind: "action", action_id: actionId });
  publish({ kind: "text", text: "Checkout had the most errors. " });
  const answer = page.getByRole("log", { name: "Answer text" });
  await expect(answer).toHaveText("Checkout had the most errors.");
  publish({ kind: "text", text: "It recorded 14 errors." });
  publish({ kind: "done", outcome: "complete" });

  const chart = page.getByRole("img", { name: title });
  await expect(answer).toHaveText("Checkout had the most errors. It recorded 14 errors.");
  await expect(chart).toHaveAttribute("aria-description", "checkout: 14; payments: 3");
  await expect(chart.locator("svg, canvas").first()).toBeVisible();
  expect(fetches).toBe(1);

  await page.reload();
  await expect(sendButton(page)).toBeEnabled();
  await expect(chart).toBeVisible();
  await expect(answer).toHaveText("Checkout had the most errors. It recorded 14 errors.");
  expect(commands[1]).toEqual({ kind: "resume", seq: 1, thread_id: threadId, after_seq: 0 });
  expect(fetches).toBe(2);

  const inspect = page.getByRole("button", { name: `Inspect ${title}` });
  const save = page.getByRole("button", { name: `Save ${title}` });
  await page.keyboard.press(tab);
  await expect(page.getByRole("button", { name: "New chat" })).toBeFocused();
  await page.keyboard.press(tab);
  await expect(questionBox(page)).toBeFocused();
  await page.keyboard.press(tab);
  await expect(sendButton(page)).toBeFocused();
  await page.keyboard.press(tab);
  await expect(inspect).toBeFocused();
  await page.keyboard.press("Enter");
  const inspector = page.getByRole("dialog", { name: `Inspect: ${title}` });
  await expect(inspector).toBeVisible();
  await expect(inspector.getByRole("figure", { name: /Query IR/ })).toBeVisible();
  await expect(inspector.getByText(sql, { exact: true })).toBeVisible();
  await expect(inspector.getByRole("region", { name: "Sample rows table" }).getByRole("table")).toContainText("checkout");
  await page.keyboard.press("Escape");
  await expect(inspector).toHaveCount(0);
  await expect(inspect).toBeFocused();

  await page.keyboard.press(tab);
  await expect(save).toBeFocused();
  await page.keyboard.press("Enter");
  const confirmation = page.getByRole("dialog", { name: "Confirm save" });
  await expect(confirmation).toContainText("Add Errors by service to Operations.");
  await expect(confirmation.getByRole("button", { name: "Cancel" })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(confirmation).not.toBeVisible();
  await expect(save).toBeFocused();
  expect(commands).toHaveLength(2);

  await page.keyboard.press("Enter");
  await page.keyboard.press(tab);
  await expect(confirmation.getByRole("button", { name: "Confirm save" })).toBeFocused();
  await page.keyboard.press("Enter");
  await expect.poll(() => commands.length).toBe(3);
  expect(commands[2]).toEqual({ kind: "confirm", seq: 2, thread_id: threadId, action_id: actionId });
  await expect(page.getByText("Saving…", { exact: true })).toBeVisible();
  await expect(page.getByText("Saved to Operations.")).toHaveCount(0);
  const saved = { ...answerContext, kind: "saved", actionId, seq: history.length + 1, reply_to: 2 };
  history.push(saved);
  expect(lastSocket).toBeDefined();
  if (lastSocket) send(lastSocket, saved);
  await expect(page.getByText("Saved to Operations.")).toBeVisible();

  await page.reload();
  await expect(page.getByText("Saved to Operations.")).toBeVisible();
  await expect(chart).toBeVisible();
  await expect(page.getByRole("button", { name: `Saved ${title}` })).toBeDisabled();
  expect(commands.map((command) => command.kind)).toEqual(["ask", "resume", "confirm", "resume"]);
  const { violations } = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa"]).analyze();
  expect(violations).toEqual([]);

  for (const [index, frame] of history.entries()) {
    if (frame.kind === "result" || frame.kind === "item" || frame.kind === "action" || frame.kind === "text") {
      history[index] = { ...answerContext, seq: frame.seq, kind: "status", status: "expired" };
    }
  }
  await page.reload();
  await expect(sendButton(page)).toBeEnabled();
  await expect(page.getByText("Answer content expired.")).toBeVisible();
  await expect(answer).toHaveCount(0);
  await expect(chart).toHaveCount(0);
  await expect(page.getByRole("button", { name: /Save(d)? Errors by service/ })).toHaveCount(0);
  expect(fetches).toBe(3);
});

const chatPath = "/acme/storefront/chat";
const resultsPath = `/v1/projects/prj_fx_storefront/chat/threads/${threadId}/results/`;
const metricPreviewId = "00000000-0000-4000-8000-000000000008";
const previewPath = `${resultsPath}r1/previews/${previewId}`;
const metricPreviewPath = `${resultsPath}r2/previews/${metricPreviewId}`;

const checkoutSeries = {
  spec_version: 1,
  primitive: "timeseries",
  title: "Checkout revenue",
  description: "Recorded in the preview window.",
  query: {
    kind: "series",
    source: { event: "evt_Checkout" },
    measures: [{ name: "revenue", agg: "sum", field: "fld_Amount" }],
    group_by: ["service"],
    time: { range: "1d", interval: "1h" },
  },
  config: { style: "line", y_format: "currency_usd" },
  layout: { w: 8, h: 4 },
  ownership: { origin: "user", pinned: true, user_modified: ["title"] },
  provenance: { created_by: "chat" },
};
const checkoutMetric = {
  ...checkoutSeries,
  primitive: "metric_tile",
  title: "Checkout totals",
  query: {
    kind: "scalar", source: { event: "evt_Checkout" },
    measures: [{ name: "revenue", agg: "sum", field: "fld_Amount" }, { name: "orders", agg: "count" }],
    time: { range: "1d" },
  },
  config: { format: "currency_usd", compare: "none" },
};
const seriesSql = "SELECT period, bucket, g0, m0 FROM frozen_checkout_series";
const metricSql = "SELECT toString(revenue) AS m0, toString(orders) AS m1 FROM frozen_checkout_total";
const exactDecimal = "12.345678901234567890";
const exactCount = "9007199254740993";
const exactTotal = "9007199254740993.25";
const seriesPreview = {
  kind: "preview", result_id: "r1", preview_id: previewId, item: checkoutSeries,
  data: {
    fits_dashboard_limits: true,
    results: [{
      binding: "", compiled_sql: seriesSql, duration_ms: 17,
      rows: [
        { period: 0, bucket: "2026-11-27 10:00:00.000000000", g0: "checkout", m0: exactDecimal },
        { period: 0, bucket: "2026-11-27 11:00:00.000000000", g0: "checkout", m0: "36.50" },
      ],
    }],
  },
};
const metricPreview = {
  kind: "preview", result_id: "r2", preview_id: metricPreviewId, item: checkoutMetric,
  data: { fits_dashboard_limits: true, results: [{ binding: "", compiled_sql: metricSql, rows: [{ m0: exactTotal, m1: exactCount }] }] },
};

async function previewConversation(page: Page, payloads: Frame[], invalid: Frame[] = []) {
  const history: Frame[] = [];
  let publish: (payload: Frame) => void = () => { throw new Error("No socket accepted the question"); };
  await page.routeWebSocket(socketPath, (socket) => listen(socket, (command) => {
    if (command.kind === "resume") {
      replayPage(socket, command, history);
      return;
    }
    expect(command.kind).toBe("ask");
    const context = { thread_id: threadId, request_id: command.request_id, reply_to: command.seq };
    publish = (payload) => {
      const frame = { ...context, ...payload, seq: history.length + 1 };
      history.push(frame);
      send(socket, frame);
    };
    for (const frame of receipt(command, 1)) {
      history.push(frame);
      send(socket, { ...frame, reply_to: command.seq });
    }
    for (const frame of invalid) send(socket, { ...context, seq: history.length + 1, ...frame });
    for (const frame of payloads) publish(frame);
  }));
  await signInWithGitHub(page, chatPath);
  await questionBox(page).fill("Show checkout activity.");
  await sendButton(page).click();
  return { publish: (frame: Frame) => publish(frame) };
}

test("production chat renders frozen native series and scalar previews with their executed evidence", async ({ page }) => {
  const requests: string[] = [];
  page.on("request", (request) => {
    const path = new URL(request.url()).pathname;
    if (path.includes("/results/") || path.includes("/dashboard/query")) requests.push(path);
  });
  await page.route(`**${previewPath}`, (route) => {
    expect(route.request().method()).toBe("GET");
    return route.fulfill({ json: seriesPreview, headers: { "Cache-Control": "no-store" } });
  });
  await page.route(`**${metricPreviewPath}`, (route) =>
    route.fulfill({ json: metricPreview, headers: { "Cache-Control": "no-store" } }));
  await previewConversation(page, [
    { kind: "result", result_id: "r8" },
    { kind: "result", result_id: "r1" },
    { kind: "item", result_id: "r1", item_id: previewId },
    { kind: "result", result_id: "r2" },
    { kind: "item", result_id: "r2", item_id: metricPreviewId },
    { kind: "done", outcome: "complete" },
  ], [
    { kind: "item", result_id: "r9", item_id: previewId, thread_id: anotherThread },
    { kind: "item", result_id: "r9", item_id: previewId, request_id: foreignRequest },
    { kind: "item", result_id: "r9", item_id: "invalid-preview" },
    { kind: "item", result_id: "r09", item_id: previewId },
    { kind: "item", result_id: "r9", item_id: previewId, item: checkoutSeries },
  ]);
  const chart = page.getByRole("img", { name: checkoutSeries.title });
  await expect(chart.locator("svg, canvas").first()).toBeVisible();
  await expect(chart).toHaveAttribute("aria-description", /Line time series.*revenue · checkout: latest \$36\.50 \(range \$12\.35 to \$36\.50\)/);
  const metric = page.getByRole("article", { name: checkoutMetric.title });
  await expect(metric).toContainText("$9,007,199,254,740,993.25");
  expect(requests.sort()).toEqual([previewPath, metricPreviewPath].sort());

  const renderId = `itm_${previewId.replaceAll("-", "")}`;
  const inspectSeries = page.locator(`[data-inspect-item="${renderId}"]`).getByRole("button", { name: `Inspect ${checkoutSeries.title}` });
  await inspectSeries.click();
  const seriesInspector = page.getByRole("dialog", { name: `Inspect: ${checkoutSeries.title}` });
  await expect(seriesInspector.getByRole("figure", { name: /Query IR/ })).toContainText("fld_Amount");
  await expect(seriesInspector.getByText("Pinned", { exact: true })).toBeVisible();
  await expect(seriesInspector.getByText(seriesSql, { exact: true })).toBeVisible();
  await expect(seriesInspector.getByText("17 ms", { exact: true })).toBeVisible();
  await expect(seriesInspector.getByText("2 sampled of 2 rows", { exact: true })).toBeVisible();
  await expect(seriesInspector.getByRole("region", { name: "Sample rows table" }).getByRole("table")).toContainText(exactDecimal);
  await page.keyboard.press("Escape");

  await page.getByRole("button", { name: `Inspect ${checkoutMetric.title}` }).click();
  const metricInspector = page.getByRole("dialog", { name: `Inspect: ${checkoutMetric.title}` });
  await expect(metricInspector.getByRole("figure", { name: /Query IR/ })).toContainText('"scalar"');
  await expect(metricInspector.getByText(metricSql, { exact: true })).toBeVisible();
  await expect(metricInspector.getByRole("region", { name: "Sample rows table" }).getByRole("table")).toContainText(exactCount);
  await expect(metricInspector.getByRole("region", { name: "Sample rows table" }).getByRole("table")).toContainText(exactTotal);

  requests.length = 0;
  await page.reload();
  await expect(chart).toBeVisible();
  await expect(inspectSeries).toBeVisible();
  await expect(metric).toBeVisible();
  expect(requests.sort()).toEqual([previewPath, metricPreviewPath].sort());
});

test("production chat refuses inaccessible or mismatched preview evidence", async ({ page }) => {
  await page.route(`**${resultsPath}*/previews/*`, (route) => {
    const path = new URL(route.request().url()).pathname;
    const payload = { ...seriesPreview, item: { ...checkoutSeries, title: "Scoped evidence canary" } };
    if (path === previewPath) return route.fulfill({ status: 404, json: payload });
    if (path === metricPreviewPath) return route.fulfill({ json: { ...payload, result_id: "r2" } });
    expect(path).toBe(`${resultsPath}r3/previews/${previewId}`);
    return route.fulfill({ json: payload });
  });
  await previewConversation(page, [
    { kind: "item", result_id: "r1", item_id: previewId },
    { kind: "item", result_id: "r2", item_id: metricPreviewId },
    { kind: "item", result_id: "r3", item_id: previewId },
    { kind: "done", outcome: "complete" },
  ]);
  await expect(page.getByText("This result is unavailable.", { exact: true })).toBeVisible();
  await expect(page.getByText("Could not load result", { exact: true })).toHaveCount(2);
  await expect(page.getByText("Scoped evidence canary", { exact: true })).toHaveCount(0);
  await expect(page.getByRole("button", { name: /Inspect / })).toHaveCount(0);
});

test("production chart fallback is bounded and keeps its actual rows and SQL inspectable", async ({ page }) => {
  const item = { ...checkoutSeries, primitive: "metric_tile", title: "Checkout per bucket", config: { format: "currency_usd" } };
  const rows = Array.from({ length: 12 }, (_, index) => ({
    period: 0, bucket: `2026-11-27 ${String(index + 10).padStart(2, "0")}:00:00`, g0: "checkout", m0: String(index + 1),
  }));
  await page.route(`**${previewPath}`, (route) => route.fulfill({ json: {
    ...seriesPreview, item, data: { fits_dashboard_limits: false, results: [{ binding: "", rows, compiled_sql: seriesSql }] },
  } }));
  await previewConversation(page, [
    { kind: "item", result_id: "r1", item_id: previewId },
    { kind: "done", outcome: "complete" },
  ]);
  const fallback = page.getByRole("region", { name: item.title });
  await expect(fallback.getByText("Showing 10 of 12 result rows.")).toBeVisible();
  await expect(fallback.getByRole("table").getByRole("row")).toHaveCount(11);
  await expect(fallback.getByRole("cell", { name: "10", exact: true })).toBeVisible();
  await expect(fallback.getByRole("cell", { name: "11", exact: true })).toHaveCount(0);
  await page.getByRole("button", { name: `Inspect ${item.title}` }).click();
  const inspector = page.getByRole("dialog", { name: `Inspect: ${item.title}` });
  await expect(inspector.getByText(seriesSql, { exact: true })).toBeVisible();
  await expect(inspector.getByText("10 sampled of 12 rows", { exact: true })).toBeVisible();
});

for (const scopeChange of ["conversation", "project", "expiry"]) {
  test(`production chat aborts a held preview after ${scopeChange} changes`, async ({ page }) => {
    await page.addInitScript(() => {
      const fetchOriginal = window.fetch;
      window.fetch = (input, init) => {
        if (typeof input === "string" && input.includes("/previews/")) {
          init?.signal?.addEventListener("abort", () => {
            document.documentElement.dataset.abortedPreview = new URL(input, location.href).pathname;
          }, { once: true });
        }
        return fetchOriginal(input, init);
      };
    });
    let release: (() => Promise<void>) | undefined;
    await page.route(`**${previewPath}`, (route) => {
      release = () => route.fulfill({ json: seriesPreview });
    });
    const chat = await previewConversation(page, [{ kind: "item", result_id: "r1", item_id: previewId }]);
    await expect(page.getByText("Loading result…")).toBeVisible();
    await expect.poll(() => release).toBeDefined();
    if (scopeChange === "conversation") {
      await page.getByRole("button", { name: "New chat" }).click();
    } else if (scopeChange === "project") {
      await page.getByRole("button", { name: /switch project/ }).click();
      await page.getByRole("link", { name: "Payments API" }).click();
      await expect(page).toHaveURL("/acme/payments/chat");
    } else {
      chat.publish({ kind: "status", status: "expired" });
      await expect(page.getByText("Answer content expired.")).toBeVisible();
    }
    await expect(page.locator("html")).toHaveAttribute("data-aborted-preview", previewPath);
    await release?.();
    await expect(page.getByText("Loading result…")).toHaveCount(0);
    await expect(page.getByRole("img", { name: checkoutSeries.title })).toHaveCount(0);
    await expect(page.getByRole("button", { name: `Inspect ${checkoutSeries.title}` })).toHaveCount(0);
  });
}

const detailsPath = `/v1/projects/prj_fx_storefront/chat/threads/${threadId}/actions/`;
const otherAction = "00000000-0000-4000-8000-000000000009";
const maxVersion = "9223372036854775807";

async function actionConversation(page: Page, actionIds: string[], holdAnswer = false) {
  const history: Frame[] = [];
  const confirmations: Frame[] = [];
  const cursors: unknown[] = [];
  let active: WebSocketRoute | undefined;
  let finish: (() => void) | undefined;
  await page.routeWebSocket(socketPath, (socket) => {
    active = socket;
    listen(socket, (command) => {
      if (command.kind === "resume") {
        cursors.push(command.after_seq);
        replayPage(socket, command, history);
      } else if (command.kind === "confirm") {
        confirmations.push(command);
      } else {
        expect(command.kind).toBe("ask");
        const context = { thread_id: threadId, request_id: command.request_id };
        const correlation = { ...context, reply_to: command.seq };
        history.push(...receipt(command, 1));
        for (const id of actionIds) {
          history.push({ ...context, kind: "action", action_id: id, seq: history.length + 1 });
        }
        finish = () => {
          for (const payload of [{ kind: "text", text: "Review these changes." }, { kind: "done", outcome: "complete" }]) {
            const frame = { ...context, ...payload, seq: history.length + 1 };
            history.push(frame);
            send(socket, { ...frame, reply_to: command.seq });
          }
        };
        send(socket, { ...history[0], reply_to: command.seq });
        send(socket, { ...history[1], reply_to: command.seq });
        send(socket, { ...correlation, kind: "action", seq: 3, action_id: otherAction, request_id: foreignRequest });
        send(socket, { ...correlation, kind: "action", status: "applied", seq: 3, action_id: otherAction });
        for (const frame of history.slice(2)) send(socket, { ...frame, reply_to: command.seq });
        if (!holdAnswer) finish();
      }
    });
  });

  return {
    confirmations, cursors, history,
    finish() {
      if (!finish) throw new Error("No answer to finish");
      finish();
    },
    socket() {
      if (!active) throw new Error("No active chat socket");
      return active;
    },
    async ask() {
      await signInWithGitHub(page, chatPath);
      await questionBox(page).fill("Prepare these changes.");
      await sendButton(page).click();
    },
  };
}

function appliedReply(command: Frame | undefined, options: { kind: string; targetId: string; version: string }): Frame {
  if (!command) throw new Error("No confirmation command");
  return {
    kind: "action", status: "applied", seq: 0, reply_to: command.seq, thread_id: threadId,
    action_id: command.action_id, action_kind: options.kind, target_id: options.targetId, version: options.version,
  };
}

const reviewAction = (page: Page, title: string) => page.getByRole("button", { name: `Review action for ${title}`, exact: true });
const confirmationDialog = (page: Page) => page.getByRole("dialog", { name: "Confirm action" });

test("production action reviews text and accepts only its correlated committed receipt", async ({ page, browserName }) => {
  const title = '<img src="x"> Error count';
  const pending = { status: "pending", kind: "update_item", target_id: "itm_PerService", action_id: actionId, title };
  const reads: string[] = [];
  let applied = false;
  await page.route(`**${detailsPath}*`, (route) => {
    const request = route.request();
    reads.push(new URL(request.url()).pathname);
    expect(request.method()).toBe("GET");
    return route.fulfill({
      headers: { "Cache-Control": "no-store" },
      json: applied ? { ...pending, status: "applied", version: maxVersion } : { ...pending, changed_fields: ["title", "<b>query</b>"] },
    });
  });
  const chat = await actionConversation(page, [actionId], true);
  await chat.ask();

  const review = reviewAction(page, title);
  await expect(review).toBeEnabled();
  expect(reads).toEqual([`${detailsPath}${actionId}`]);
  await expect(page.getByText("Update dashboard item", { exact: false }).first()).toBeVisible();
  const dialog = confirmationDialog(page);
  const confirm = dialog.getByRole("button", { name: "Confirm action" });
  await review.focus();
  await page.keyboard.press("Enter");
  await expect(dialog.getByRole("button", { name: "Cancel" })).toBeFocused();
  await expect(dialog).toContainText(title);
  await expect(dialog).toContainText("title, <b>query</b>");
  await expect(dialog.locator("img, b")).toHaveCount(0);
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  await expect(review).toBeFocused();
  expect(chat.confirmations).toHaveLength(0);

  await page.keyboard.press("Enter");
  await page.keyboard.press(browserName === "webkit" ? "Alt+Tab" : "Tab");
  await expect(confirm).toBeFocused();
  await page.keyboard.press("Enter");
  await expect.poll(() => chat.confirmations).toEqual([{ kind: "confirm", seq: 2, thread_id: threadId, action_id: actionId }]);
  await expect(review).toBeFocused();
  await expect(page.getByText("Applying action…")).toBeVisible();
  const ack = appliedReply(chat.confirmations[0], { kind: pending.kind, targetId: pending.target_id, version: maxVersion });

  for (const fields of [
    { reply_to: 1 }, { thread_id: anotherThread }, { action_id: otherAction },
    { action_kind: "save_item" }, { target_id: "itm_Another" },
    { version: 1 }, { version: "9223372036854775808" }, { version: "01" }, { version: "0" },
    { seq: chat.history.length + 1, request_id: chat.history[0]?.request_id },
  ]) send(chat.socket(), { ...ack, ...fields });
  chat.finish();
  await expect(page.getByRole("log", { name: "Answer text" })).toHaveText("Review these changes.");
  await expect(page.getByText("Applying action…")).toBeVisible();
  await expect(page.getByText(/Applied at version/)).toHaveCount(0);

  applied = true;
  send(chat.socket(), ack);
  await expect(page.getByText(`Applied at version ${maxVersion}.`)).toBeVisible();
  await expect(page.getByRole("button", { name: `Applied action for ${pending.target_id}` })).toBeDisabled();
  await chat.socket().close({ code: 1012 });
  await expect.poll(() => chat.cursors).toEqual([chat.history.length]);
  await expect(page.getByText(`Applied at version ${maxVersion}.`)).toBeVisible();
  expect(reads).toEqual([`${detailsPath}${actionId}`, `${detailsPath}${actionId}`]);
  expect(chat.confirmations).toHaveLength(1);
});

test("production replay restores a lost confirmation from GET and hides inaccessible actions", async ({ page }) => {
  const title = "Checkout error alert";
  const targetId = "alr_Checkout";
  const pending = { action_id: actionId, kind: "create_alert", target_id: targetId, status: "pending", title };
  const applied = { action_id: actionId, kind: "create_alert", target_id: targetId, status: "applied", version: "17" };
  let status: Frame = pending;
  let reads = 0;
  await page.route(`**${detailsPath}${actionId}`, (route) => {
    reads++;
    return route.fulfill({ headers: { "Cache-Control": "no-store" }, json: status });
  });
  let deniedReads = 0;
  await page.route(`**${detailsPath}${otherAction}`, (route) => {
    deniedReads++;
    return route.fulfill({
      status: 404, headers: { "Cache-Control": "no-store" },
      json: { kind: "save_item", action_id: otherAction, title: "Inaccessible action title" },
    });
  });
  const chat = await actionConversation(page, [actionId, otherAction]);
  await chat.ask();
  await reviewAction(page, title).click();
  const dialog = confirmationDialog(page);
  await expect(dialog.getByRole("heading", { name: "Create alert" })).toBeVisible();
  await expect(dialog.getByText("Fields to update")).toHaveCount(0);
  expect(chat.confirmations).toHaveLength(0);
  await dialog.getByRole("button", { name: "Confirm action" }).click();
  await expect.poll(() => chat.confirmations).toHaveLength(1);
  await expect(page.getByText(/Applied at version/)).toHaveCount(0);
  status = applied;
  await chat.socket().close({ code: 1012, reason: "reply lost after commit" });

  const receipt = page.getByText("Applied at version 17.");
  await expect(receipt).toBeVisible();
  await expect(reviewAction(page, title)).toHaveCount(0);
  await page.reload();
  await expect(receipt).toBeVisible();
  await expect(page.getByText("Inaccessible action title")).toHaveCount(0);
  await expect(page.getByRole("button", { name: /Review action/ })).toHaveCount(0);
  await expect(page.getByRole("alert")).toHaveCount(0);
  await expect.poll(() => deniedReads).toBe(3);
  expect(reads).toBe(3);
  expect(chat.cursors).toEqual([chat.history.length, 0]);
  expect(chat.confirmations).toHaveLength(1);
});

test("production action load and confirmation failures can be retried with fresh consent", async ({ page }) => {
  const title = "Add dashboard note";
  const pending = { action_id: actionId, status: "pending", kind: "save_item", target_id: "itm_Note", title };
  let reads = 0;
  await page.route(`**${detailsPath}${actionId}`, (route) => {
    const headers = { "Cache-Control": "no-store" };
    switch (++reads) {
      case 1: return route.fulfill({ status: 503, headers });
      case 2: return route.fulfill({ headers, json: { ...pending, action_id: otherAction, title: "Wrong action title" } });
      default: return route.fulfill({ headers, json: pending });
    }
  });
  const chat = await actionConversation(page, [actionId]);
  await chat.ask();
  const retry = page.getByRole("button", { name: "Retry", exact: true });
  await expect(page.getByText("Could not load action details.")).toBeVisible();
  await retry.click();
  await expect.poll(() => reads).toBe(2);
  await expect(page.getByText("Could not load action details.")).toBeVisible();
  await expect(page.getByText("Wrong action title")).toHaveCount(0);
  await retry.click();

  const review = reviewAction(page, title);
  const dialog = confirmationDialog(page);
  const confirm = dialog.getByRole("button", { name: "Confirm action" });
  await review.click();
  await expect(dialog.getByRole("heading", { name: "Save dashboard item" })).toBeVisible();
  await confirm.click();
  await expect.poll(() => chat.confirmations).toHaveLength(1);
  send(chat.socket(), { kind: "error", seq: 0, reply_to: chat.confirmations[0]?.seq, code: "storage_unavailable" });
  await expect(page.getByText("Chat could not complete the request.")).toBeVisible();
  await expect(page.getByText(/Applied at version/)).toHaveCount(0);
  await expect(review).toBeDisabled();
  await retry.click();
  await expect(review).toBeEnabled();
  expect(reads).toBe(4);
  expect(chat.confirmations).toHaveLength(1);

  await review.click();
  await confirm.click();
  await expect.poll(() => chat.confirmations).toHaveLength(2);
  send(chat.socket(), appliedReply(chat.confirmations[1], { kind: pending.kind, targetId: pending.target_id, version: "1" }));
  await expect(page.getByText("Applied at version 1.")).toBeVisible();
});

for (const scopeChange of ["conversation", "project"]) {
  test(`a held action detail cannot surface after switching ${scopeChange}`, async ({ page }) => {
    const title = "Old scope action";
    let release: (() => Promise<void>) | undefined;
    await page.route(`**${detailsPath}${actionId}`, (route) => {
      release = () => route.fulfill({
        headers: { "Cache-Control": "no-store" },
        json: { action_id: actionId, status: "pending", kind: "save_item", target_id: "itm_Note", title },
      });
    });
    const chat = await actionConversation(page, [actionId]);
    await chat.ask();
    await expect(page.getByText("Loading action…")).toBeVisible();
    await expect.poll(() => release).toBeDefined();
    if (scopeChange === "conversation") {
      await page.getByRole("button", { name: "New chat" }).click();
      await expect(questionBox(page)).toBeFocused();
    } else {
      await page.getByRole("button", { name: /switch project/ }).click();
      await page.getByRole("link", { name: "Payments API" }).click();
      await expect(page).toHaveURL("/acme/payments/chat");
    }
    await expect(sendButton(page)).toBeEnabled();
    await release?.();
    await expect(page.getByText("Loading action…")).toHaveCount(0);
    await expect(reviewAction(page, title)).toHaveCount(0);
    expect(chat.confirmations).toHaveLength(0);
  });
}
