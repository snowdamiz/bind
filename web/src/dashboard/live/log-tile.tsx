import { createMemo, createSignal, onCleanup } from "solid-js";
import { ApiFailure } from "../../api/client.ts";
import { wireCursor, type LogCursor, type LogLine } from "../../api/logs.ts";
import { loaded, newestNs, olderFailed, olderLoaded, olderStarted, takeLive } from "../../logs/stream.ts";
import { INT64_MAX } from "../../logs/time.ts";
import { ItemRenderer } from "../builder/item-renderer.tsx";
import type { ItemSpec } from "../builder/spec.ts";
import type { LogStreamState } from "../primitives/log_stream/log-stream.tsx";
import { readLogPage, type createDashboardLogSocket, type LogHistoryResult } from "./logs.ts";

const ITEM_LINE_CAP = 1000;
const emptyCatalog = { events: [], entities: [], alertRules: [] };

export function DashboardLogTile(props: {
  item: Extract<ItemSpec, { primitive: "log_stream" }>;
  initial: LogHistoryResult;
  project: string;
  filter: string;
  token: () => string | undefined;
  onExpired: () => void;
  subscribe: ReturnType<typeof createDashboardLogSocket>;
}) {
  const controller = new AbortController();
  const [stream, setStream] = createSignal(loaded(props.initial.page, ITEM_LINE_CAP));
  const [notice, setNotice] = createSignal<string>();
  const [failed, setFailed] = createSignal<string>();
  let frame = 0;
  let incoming: LogLine[] = [];
  let loadingOlder = false;
  let reloading = false;
  const historyUntil = BigInt(props.initial.body.until_ns);
  const historyFrom = BigInt(props.initial.body.from_ns);

  function problem(error: unknown) {
    if (error instanceof ApiFailure && error.reason.kind === "status") {
      if (error.reason.status === 401) props.onExpired();
      if (error.reason.status === 401 || error.reason.status === 404) setFailed(error.message);
    }
    return error instanceof Error ? error.message : "Logs could not be loaded.";
  }

  function scheduleRows() {
    if (frame || reloading || !incoming.length) return;
    frame = requestAnimationFrame(() => {
      frame = 0;
      if (failed() || reloading) return;
      const batch = incoming;
      incoming = [];
      setStream((current) => takeLive(current, batch, true, ITEM_LINE_CAP));
      setNotice(undefined);
    });
  }

  async function loadOlder(cursor: LogCursor) {
    const csrf = props.token();
    if (!csrf || loadingOlder || reloading || failed()) return;
    const edge = stream().older;
    if (edge.kind !== "more" && edge.kind !== "failed") return;
    loadingOlder = true;
    setStream(olderStarted);
    const until = cursor.tsNs < historyUntil ? historyUntil : cursor.tsNs + 1n;
    const oldest = until - 2_592_000_000_000_000n;
    try {
      const page = await readLogPage(props.project, {
        ...props.initial.body, until_ns: String(until), from_ns: String(historyFrom > oldest ? historyFrom : oldest),
        page_after: wireCursor(cursor),
      }, csrf, controller.signal);
      if (!controller.signal.aborted) setStream((current) => olderLoaded(current, cursor, page, ITEM_LINE_CAP));
    } catch (error) {
      if (!controller.signal.aborted) setStream((current) => olderFailed(current, cursor, new Error(problem(error))));
    } finally {
      loadingOlder = false;
    }
  }

  async function reloadHistory() {
    const csrf = props.token();
    if (!csrf || reloading) return;
    reloading = true;
    incoming = [];
    setStream(loaded({ rows: [], next: null }));
    setNotice("Refreshing log history.");
    try {
      const page = await readLogPage(props.project, props.initial.body, csrf, controller.signal);
      if (!controller.signal.aborted) {
        setStream(loaded(page, ITEM_LINE_CAP));
        setNotice(undefined);
      }
    } catch (error) {
      if (!controller.signal.aborted) setFailed(problem(error));
    } finally {
      reloading = false;
      scheduleRows();
    }
  }

  const stop = props.initial.follow ? props.subscribe(props.item.id, {
    query: () => {
      const newest = newestNs(stream());
      const from = newest !== null && newest > historyUntil ? newest : historyUntil;
      return { ...props.initial.body, from_ns: String(from), until_ns: String(INT64_MAX) };
    },
    onRows(rows) {
      if (failed()) return;
      incoming = [...incoming, ...rows].slice(-ITEM_LINE_CAP);
      scheduleRows();
    },
    onStatus(status) {
      if (status.kind === "open") setNotice(undefined);
      if (status.kind !== "retrying") return;
      if (status.reason === "Your session ended. Sign in again."
        || status.reason === "You no longer have access to this project.") {
        setFailed(status.reason);
        setStream(loaded({ rows: [], next: null }));
        stop?.();
        props.onExpired();
      } else if (status.reason.includes("Live results changed")) {
        void reloadHistory();
      } else {
        setNotice(status.reason || (status.opened ? "Live delivery interrupted. Reconnecting…" : "Live delivery unavailable. Reconnecting…"));
      }
    },
    onProblem(detail) { setNotice(detail); },
  }) : undefined;

  onCleanup(() => {
    controller.abort();
    cancelAnimationFrame(frame);
    stop?.();
  });

  const data = createMemo(() => {
    const failure = failed();
    const liveNotice = notice();
    const { rows, older } = stream();
    const next = "cursor" in older ? older.cursor : null;
    let state: LogStreamState;
    if (failure) state = { kind: "error", message: failure };
    else if (older.kind === "failed") state = {
      kind: "partial", message: older.error instanceof Error ? older.error.message : "Older logs could not be loaded.", rows, next,
    };
    else if (liveNotice || older.kind === "capped") state = {
      kind: "partial", message: liveNotice ?? "Showing the most recent 1,000 lines.", rows, next,
    };
    else if (!rows.length) state = { kind: "empty", filter: props.filter };
    else state = { kind: "ready", rows, next };
    return { log_stream: state, logControls: { loadOlder, loadingOlder: older.kind === "loading" } };
  });

  return <ItemRenderer item={{ ...props.item, config: { ...props.item.config, live: props.initial.follow } }}
    data={data()} catalog={emptyCatalog} activeFilterSummary={props.filter} />;
}
