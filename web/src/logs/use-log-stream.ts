import { createEffect, createMemo, createSignal, type Accessor } from "solid-js";
import { queryLogs, watchLogs, type LiveStatus, type LogLine } from "../api/logs.ts";
import type { ApiErrorBody } from "../api/client.ts";
import { loaded, newestNs, olderFailed, olderLoaded, olderStarted, release, takeLive, type Stream } from "./stream.ts";
import { nowNs, resolveRange } from "./time.ts";
import { liveBody, pageBody, viewKey, type LogView } from "./view.ts";

export type LogsState =
  | { kind: "loading" }
  | { kind: "ready"; stream: Stream }
  | { kind: "refused"; error: ApiErrorBody }
  | { kind: "failed"; error: unknown };

export type Live = { kind: "off" } | LiveStatus;

// "scroll" lifts itself when the reader scrolls back to the top. "user" waits for Resume.
export type Pause = null | "scroll" | "user";

type Question = { projectId: string; view: LogView; csrfToken: string };
type Source = Question & { generation: number };

type Options = {
  source: Accessor<Question>;
  onSignedOut: () => void;
};

export class OlderPageRefused extends Error {
  constructor(readonly body: ApiErrorBody) {
    super(body.message);
  }
}

export function createLogStream(options: Options) {
  const [generation, setGeneration] = createSignal(0);
  const [state, setState] = createSignal<LogsState>({ kind: "loading" });
  const [live, setLive] = createSignal<Live>({ kind: "off" });
  const [pause, setPause] = createSignal<Pause>(null);
  const [problem, setProblem] = createSignal<string | null>(null);

  // Only a change to the question restarts the stream. A new CSRF token is used from the next restart.
  const source = createMemo(
    (): Source => ({ ...options.source(), generation: generation() }),
    { equals: (a, b) => a.projectId === b.projectId && a.generation === b.generation && viewKey(a.view) === viewKey(b.view) },
  );

  let current: Stream | null = null;
  let loadOlder: () => void = () => undefined;

  function commit(next: Stream) {
    current = next;
    setState({ kind: "ready", stream: next });
  }

  createEffect(source, ({ projectId, view, csrfToken }) => {
    const bounds = resolveRange(view.range, nowNs());
    let disposed = false;
    let stopLive = () => undefined as void;
    let inbox: LogLine[] = [];
    let frame = 0;
    let olderInFlight = false;
    current = null;
    setState({ kind: "loading" });
    setLive(view.live ? { kind: "connecting" } : { kind: "off" });
    setPause(null);
    setProblem(null);

    const following = () => pause() === null;

    // Socket messages queue here and join the stream once per animation frame, however fast they come.
    function flush() {
      frame = 0;
      if (disposed || !current || inbox.length === 0) return;
      const batch = inbox;
      inbox = [];
      commit(takeLive(current, batch, following()));
    }

    function startLive() {
      stopLive = watchLogs(projectId, {
        subscription: () => {
          const newest = current ? newestNs(current) : null;
          return liveBody(view, newest !== null && newest > bounds.untilNs ? newest : bounds.untilNs);
        },
        onStatus: (status) => {
          if (!disposed) setLive(status);
        },
        onRows: (rows) => {
          if (disposed) return;
          inbox.push(...rows);
          if (!frame) frame = requestAnimationFrame(flush);
        },
        onProblem: (detail) => {
          if (!disposed) setProblem(detail);
        },
      });
    }

    queryLogs(projectId, pageBody(view, bounds, null), csrfToken).then(
      (result) => {
        if (disposed) return;
        if (result.kind === "signed_out") return options.onSignedOut();
        if (result.kind === "refused") return setState({ kind: "refused", error: result.error });
        commit(loaded(result.page));
        if (view.live) startLive();
      },
      (error: unknown) => {
        if (!disposed) setState({ kind: "failed", error });
      },
    );

    loadOlder = () => {
      if (disposed || olderInFlight || !current) return;
      const older = current.older;
      if (older.kind !== "more" && older.kind !== "failed") return;
      const cursor = older.cursor;
      olderInFlight = true;
      commit(olderStarted(current));
      queryLogs(projectId, pageBody(view, bounds, cursor), csrfToken)
        .then(
          (result) => {
            if (disposed || !current) return;
            if (result.kind === "signed_out") return options.onSignedOut();
            if (result.kind === "refused") return commit(olderFailed(current, cursor, new OlderPageRefused(result.error)));
            commit(olderLoaded(current, cursor, result.page));
          },
          (error: unknown) => {
            if (!disposed && current) commit(olderFailed(current, cursor, error));
          },
        )
        .finally(() => {
          olderInFlight = false;
        });
    };

    return () => {
      disposed = true;
      cancelAnimationFrame(frame);
      stopLive();
    };
  });

  function resume() {
    setPause(null);
    if (current) commit(release(current));
  }

  return {
    state,
    live,
    pause,
    problem,
    loadOlder: () => loadOlder(),
    retry: () => setGeneration((n) => n + 1),
    pauseTail: () => setPause("user"),
    resume,
    scrolled(offset: number, rowHeight: number) {
      if (live().kind === "off") return;
      if (offset > rowHeight && pause() === null) setPause("scroll");
      else if (offset < 1 && pause() === "scroll") resume();
    },
  };
}
