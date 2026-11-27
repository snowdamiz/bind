import * as v from "valibot";
import type { LogIrFilter } from "../dashboard/controls/query-ir.ts";
import { apiSocketUrl, ApiFailure, readBody, readError, send, unexpectedStatus, type ApiErrorBody, type ApiPath } from "./client.ts";
import { decimal, I64_MAX, U64_MAX } from "./wire.ts";
import { QueryInspection } from "./query-inspection.ts";

const TimestampNs = v.union([
  decimal(I64_MAX, "Int64"),
  v.pipe(v.string(), v.check((text) => /^-[1-9][0-9]{0,18}$/.test(text)
    && (text.length < 20 || text.slice(1) <= "9223372036854775808"), "must fit in Int64")),
]);
const U64 = decimal(U64_MAX, "UInt64");

const WireCursor = v.object({ ts_ns: TimestampNs, rec_seq: U64 });
export type WireCursor = v.InferOutput<typeof WireCursor>;

const WireRow = v.object({
  ts_ns: TimestampNs,
  rec_seq: U64,
  env: v.string(),
  service: v.string(),
  release: v.string(),
  severity: v.pipe(v.number(), v.integer(), v.minValue(0), v.maxValue(255)),
  template_id: U64,
  event_id: U64,
  body: v.string(),
});

export type LogLine = {
  tsNs: bigint;
  recSeq: bigint;
  env: string;
  service: string;
  release: string;
  severity: number;
  templateId: string;
  eventId: string;
  body: string;
};

export type LogCursor = { tsNs: bigint; recSeq: bigint };

function toLine(row: v.InferOutput<typeof WireRow>): LogLine {
  return {
    tsNs: BigInt(row.ts_ns),
    recSeq: BigInt(row.rec_seq),
    env: row.env,
    service: row.service,
    release: row.release,
    severity: row.severity,
    templateId: row.template_id,
    eventId: row.event_id,
    body: row.body,
  };
}

// Newest first, the order of the logs kind: ts descending, then rec_seq descending.
export function compareLines(a: LogCursor, b: LogCursor): number {
  if (a.tsNs !== b.tsNs) return a.tsNs > b.tsNs ? -1 : 1;
  if (a.recSeq !== b.recSeq) return a.recSeq > b.recSeq ? -1 : 1;
  return 0;
}

export function lineKey(line: LogCursor): string {
  return `${line.tsNs}-${line.recSeq}`;
}

export function wireCursor(cursor: LogCursor): WireCursor {
  return { ts_ns: cursor.tsNs.toString(), rec_seq: cursor.recSeq.toString() };
}

const Rows = v.pipe(
  v.array(v.pipe(WireRow, v.transform(toLine))),
  v.check((rows) => rows.every((row, i) => i === 0 || compareLines(rows[i - 1]!, row) < 0), "rows must be newest first by (ts_ns, rec_seq), each once"),
);
export { Rows as LogRows };

const Page = v.object({
  rows: Rows,
  next_cursor: v.nullable(v.pipe(WireCursor, v.transform((c): LogCursor => ({ tsNs: BigInt(c.ts_ns), recSeq: BigInt(c.rec_seq) })))),
  inspection: v.optional(QueryInspection),
});

export type LogsQueryBody = {
  kind: "logs";
  from_ns: string;
  until_ns: string;
  text?: string;
  filters?: readonly LogIrFilter[];
  limit?: number;
  page_after?: WireCursor;
};

export type LogPage = { rows: LogLine[]; next: LogCursor | null; inspection?: QueryInspection | undefined };

export type LogsResult =
  | { kind: "page"; page: LogPage }
  | { kind: "refused"; status: number; error: ApiErrorBody }
  | { kind: "signed_out" };

const projectPath = (projectId: string) => `/v1/projects/${encodeURIComponent(projectId)}/logs` as const;

export async function queryLogs(projectId: string, body: LogsQueryBody, csrfToken: string, signal?: AbortSignal,
  inspect = false): Promise<LogsResult> {
  const path: ApiPath = `${projectPath(projectId)}/query${inspect ? "?inspect=1" : ""}`;
  const response = await send(path, { method: "POST", json: body, csrfToken, ...(signal ? { signal } : {}) });
  if (response.status === 401) return { kind: "signed_out" };
  if (!response.ok) {
    const error = await readError(response);
    if (error && response.status >= 400 && response.status < 500) return { kind: "refused", status: response.status, error };
    throw unexpectedStatus(path, response, error);
  }
  const page = await readBody(path, response, Page);
  const from = BigInt(body.from_ns);
  const until = BigInt(body.until_ns);
  const outside = page.rows.find((row) => row.tsNs < from || row.tsNs >= until);
  if (outside) {
    const detail = `row ${lineKey(outside)} lies outside the requested range`;
    throw new ApiFailure(path, { kind: "contract", detail }, `${path} answered in an unexpected shape: ${detail}`);
  }
  if (body.page_after && page.rows[0] && compareLines({ tsNs: BigInt(body.page_after.ts_ns), recSeq: BigInt(body.page_after.rec_seq) }, page.rows[0]) >= 0) {
    const detail = "the first row is not older than page_after";
    throw new ApiFailure(path, { kind: "contract", detail }, `${path} answered in an unexpected shape: ${detail}`);
  }
  return { kind: "page", page: { rows: page.rows, next: page.next_cursor, inspection: page.inspection } };
}

const LiveEnvelope = v.object({ type: v.string() });
const LiveRows = v.object({
  type: v.literal("logs"),
  item: v.optional(v.string()),
  rows: v.array(v.pipe(WireRow, v.transform(toLine))),
});

export type LiveStatus =
  | { kind: "connecting" }
  | { kind: "open" }
  | { kind: "retrying"; attempt: number; delayMs: number; opened: boolean; code: number; reason: string };

type LiveHandlers = {
  subscription: () => LogsQueryBody;
  onStatus: (status: LiveStatus) => void;
  onRows: (rows: LogLine[]) => void;
  onProblem: (detail: string) => void;
};

type DashboardLogSubscription = { id: string; query: LogsQueryBody };

const RETRY_MS = [1000, 2000, 5000, 10_000];
const HEALTHY_AFTER_MS = 10_000;

export function watchLogs(projectId: string, handlers: LiveHandlers): () => void {
  return watchProjectLogs(projectId, handlers.subscription, handlers, (message) => {
    if (message.item === undefined) handlers.onRows(message.rows);
  });
}

export function watchDashboardLogs(projectId: string, handlers: {
  subscription: () => readonly DashboardLogSubscription[];
  onStatus: LiveHandlers["onStatus"];
  onRows: (item: string, rows: LogLine[]) => void;
  onProblem: LiveHandlers["onProblem"];
}): () => void {
  return watchProjectLogs(projectId, () => ({ type: "dashboard_logs", streams: handlers.subscription() }), handlers, (message) => {
    if (message.item !== undefined) handlers.onRows(message.item, message.rows);
  });
}

function watchProjectLogs(
  projectId: string,
  subscription: () => object,
  handlers: Pick<LiveHandlers, "onStatus" | "onProblem">,
  onMessage: (message: v.InferOutput<typeof LiveRows>) => void,
): () => void {
  const url = apiSocketUrl(`${projectPath(projectId)}/live`);
  let socket: WebSocket | null = null;
  let retry: ReturnType<typeof setTimeout> | undefined;
  let healthy: ReturnType<typeof setTimeout> | undefined;
  let attempt = 0;
  let stopped = false;

  // The backoff resets once a socket delivers a message or stays open a while, so a server that accepts and
  // then closes at once still backs off.
  function connect() {
    let opened = false;
    handlers.onStatus({ kind: "connecting" });
    const ws = new WebSocket(url);
    socket = ws;
    ws.onopen = () => {
      opened = true;
      healthy = setTimeout(() => (attempt = 0), HEALTHY_AFTER_MS);
      ws.send(JSON.stringify(subscription()));
      handlers.onStatus({ kind: "open" });
    };
    ws.onmessage = (event) => {
      attempt = 0;
      const message = parseMessage(event.data, handlers.onProblem);
      if (message && message.rows.length > 0) onMessage(message);
    };
    ws.onclose = (event) => {
      clearTimeout(healthy);
      if (stopped) return;
      const delayMs = RETRY_MS[Math.min(attempt, RETRY_MS.length - 1)]!;
      attempt += 1;
      handlers.onStatus({ kind: "retrying", attempt, delayMs, opened, code: event.code, reason: event.reason });
      retry = setTimeout(connect, delayMs);
    };
  }

  connect();
  return () => {
    stopped = true;
    clearTimeout(retry);
    clearTimeout(healthy);
    if (!socket) return;
    socket.onopen = socket.onmessage = socket.onclose = null;
    socket.close();
  };
}

function parseMessage(data: unknown, onProblem: (detail: string) => void): v.InferOutput<typeof LiveRows> | null {
  let json: unknown;
  try {
    json = JSON.parse(String(data));
  } catch {
    onProblem("a message is not JSON");
    return null;
  }
  const envelope = v.safeParse(LiveEnvelope, json);
  if (!envelope.success || envelope.output.type !== "logs") return null;
  const parsed = v.safeParse(LiveRows, json);
  if (!parsed.success) {
    onProblem(`a logs message is in an unexpected shape: ${v.summarize(parsed.issues)}`);
    return null;
  }
  return parsed.output;
}
