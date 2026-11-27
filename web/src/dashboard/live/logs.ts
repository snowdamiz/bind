import { createEffect, onCleanup } from "solid-js";
import { ApiFailure, type ApiPath } from "../../api/client.ts";
import { queryLogs, watchDashboardLogs, type LogLine, type LiveStatus, type LogPage, type LogsQueryBody } from "../../api/logs.ts";
import { INT64_MAX, nowNs, parseSignedInstant } from "../../logs/time.ts";
import type { LogsItemQuery } from "../controls/query-ir.ts";

const SECOND = 1_000_000_000n;
const DAY = 86_400n * SECOND;
const units = new Map([["s", SECOND], ["m", 60n * SECOND], ["h", 3600n * SECOND], ["d", DAY], ["w", 7n * DAY]]);

function logBounds(time: LogsItemQuery["time"]): { from: bigint; until: bigint } {
  if ("range" in time) {
    const interval = /^([1-9][0-9]{0,18})([smhdw])$/.exec(time.range);
    const unit = interval?.[2] ? units.get(interval[2]) : undefined;
    if (!interval?.[1] || !unit) throw new Error("Use a valid log time range.");
    const until = nowNs();
    return { from: until - BigInt(interval[1]) * unit, until };
  }
  if ("from_ns" in time) return { from: BigInt(time.from_ns), until: BigInt(time.until_ns) };
  const from = parseSignedInstant(time.from);
  const until = parseSignedInstant(time.until);
  if (from === null || until === null) throw new Error("Use a valid log time range.");
  return { from, until };
}

export type LogHistoryResult = {
  kind: "logs";
  body: LogsQueryBody;
  page: LogPage;
  follow: boolean;
  queried_at_ms: number;
};

export async function readLogPage(project: string, body: LogsQueryBody, csrf: string, signal: AbortSignal, inspect = false) {
  const result = await queryLogs(project, body, csrf, signal, inspect);
  if (result.kind === "page") return result.page;
  const path: ApiPath = `/v1/projects/${encodeURIComponent(project)}/logs/query`;
  if (result.kind === "signed_out") {
    throw new ApiFailure(path, { kind: "status", status: 401, code: "unauthenticated" }, "Sign in to load logs.");
  }
  const problem = result.error;
  throw new ApiFailure(path, { kind: "status", status: result.status, code: problem.code },
    problem.fix ? problem.message + " " + problem.fix : problem.message);
}

export async function readLogHistory(project: string, query: LogsItemQuery, live: boolean, csrf: string,
  signal: AbortSignal): Promise<LogHistoryResult> {
  const { from, until } = logBounds(query.time);
  if (from < -INT64_MAX - 1n || until > INT64_MAX || from >= until || until - from > 30n * DAY) {
    throw new Error("Use a nonempty log time range of at most 30 days.");
  }
  const body: LogsQueryBody = {
    kind: "logs", from_ns: String(from), until_ns: String(until), limit: query.limit ?? 100,
    ...(query.filters ? { filters: query.filters } : {}),
    ...(query.text ? { text: query.text } : {}),
  };
  const page = await readLogPage(project, body, csrf, signal, true);
  return { kind: "logs", body, page, follow: live && "range" in query.time, queried_at_ms: Date.now() };
}

type LogStreamListener = {
  query: () => LogsQueryBody;
  onRows: (rows: LogLine[]) => void;
  onStatus: (status: LiveStatus) => void;
  onProblem: (detail: string) => void;
};

export function createDashboardLogSocket(project: string, historyReady: () => boolean) {
  const listeners = new Map<string, LogStreamListener>();
  let refresh: ReturnType<typeof setTimeout> | undefined;
  let close = () => {};
  let disposed = false;

  function connect() {
    if (!historyReady()) return;
    close();
    const entries = [...listeners.entries()];
    const active = new Map(entries.slice(0, 6));
    for (const [, listener] of entries.slice(6)) {
      listener.onProblem("This page can follow up to six log streams. History remains available.");
    }
    if (!active.size) return;
    close = watchDashboardLogs(project, {
      subscription: () => [...active].map(([id, listener]) => ({ id, query: listener.query() })),
      onRows: (item, rows) => {
        const listener = active.get(item);
        if (listener && listeners.get(item) === listener) listener.onRows(rows);
      },
      onStatus: (status) => {
        for (const [item, listener] of active) if (listeners.get(item) === listener) listener.onStatus(status);
      },
      onProblem: (detail) => {
        for (const [item, listener] of active) if (listeners.get(item) === listener) listener.onProblem(detail);
      },
    });
  }

  function schedule() {
    if (disposed) return;
    clearTimeout(refresh);
    refresh = setTimeout(connect, 25);
  }

  createEffect(historyReady, (ready) => {
    if (ready) schedule();
  });

  onCleanup(() => {
    disposed = true;
    clearTimeout(refresh);
    close();
    listeners.clear();
  });
  return (id: string, listener: LogStreamListener) => {
    listeners.set(id, listener);
    schedule();
    return () => {
      if (listeners.get(id) === listener) listeners.delete(id);
      schedule();
    };
  };
}
