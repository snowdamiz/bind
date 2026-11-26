import { createEffect, createMemo, createSignal, Match, Show, Switch, useContext } from "solid-js";
import { useSearchParams } from "@solidjs/router";
import logsIcon from "lucide-static/icons/scroll-text.svg?raw";
import { lineKey, type LogLine } from "../api/logs.ts";
import { installPath } from "../lib/paths.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { explainFailure } from "../pages/failure.tsx";
import { SessionContext, signedIn } from "../session/session.tsx";
import { ProjectContext } from "../shell/project-context.ts";
import { Button, buttonClass } from "../ui/button.tsx";
import { Icon } from "../ui/icon.tsx";
import { Notice } from "../ui/notice.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { addFilter, type TextField } from "./filters.ts";
import { LogDetail } from "./log-detail.tsx";
import { LogList, ROW_HEIGHT } from "./log-list.tsx";
import type { Stream } from "./stream.ts";
import { findPreset } from "./time.ts";
import { FilterBar, Toolbar } from "./toolbar.tsx";
import { createLogStream, type Live, type Pause } from "./use-log-stream.ts";
import { parseView, viewSearch, type LogView } from "./view.ts";
import styles from "./logs-page.module.css";

const count = new Intl.NumberFormat();
const SUGGESTIONS = 30;

export function LogsPage() {
  const project = useContext(ProjectContext);
  const { state: session, reload } = useContext(SessionContext);
  const [search, setSearch] = useSearchParams();
  const parsed = createMemo(() => parseView(search));
  const view = () => parsed().view;
  useDocumentTitle(() => `Logs · ${project().name}`);

  const logs = createLogStream({
    source: () => ({ projectId: project().id, view: parsed().view, csrfToken: signedIn(session())?.csrfToken ?? "" }),
    onSignedOut: () => void reload().catch(() => undefined),
  });

  const [selected, setSelected] = createSignal<LogLine | null>(null);
  createEffect(
    () => project().id,
    () => {
      setSelected(null);
    },
  );

  let scrollTop = () => undefined as void;

  function change(next: Partial<LogView>, options: { replace?: boolean } = {}) {
    setSearch(viewSearch({ ...view(), ...next }), { replace: options.replace ?? false });
  }

  const stream = createMemo(() => {
    const state = logs.state();
    return state.kind === "ready" ? state.stream : null;
  });
  const failed = createMemo(() => {
    const state = logs.state();
    return state.kind === "failed" ? state : null;
  });
  const refused = createMemo(() => {
    const state = logs.state();
    return state.kind === "refused" ? state : null;
  });
  const selectedKey = createMemo(() => {
    const line = selected();
    return line ? lineKey(line) : null;
  });

  function suggest(field: TextField): string[] {
    const counts = new Map<string, number>();
    for (const line of stream()?.rows ?? []) {
      const value = line[field];
      if (value) counts.set(value, (counts.get(value) ?? 0) + 1);
    }
    return [...counts.entries()]
      .sort((a, b) => b[1] - a[1])
      .slice(0, SUGGESTIONS)
      .map(([value]) => value);
  }

  function showNew() {
    logs.resume();
    scrollTop();
  }

  return (
    <section class={styles.page} aria-labelledby="logs-title">
      <header class={styles.header}>
        <p class={styles.eyebrow}>
          {project().org.name} / {project().name}
        </p>
        <h1 id="logs-title">Logs</h1>
      </header>
      <Toolbar view={view()} onChange={change} />
      <FilterBar filters={view().filters} suggest={suggest} onChange={(filters) => change({ filters })} />
      <Show when={parsed().ignored.length > 0}>
        <Notice tone="info" title="Part of this link was not applied">
          Bind ignored {parsed().ignored.join(", ")}.
        </Notice>
      </Show>
      <Show when={logs.problem()}>
        {(detail) => (
          <Notice tone="danger" title="Live tail got a message it could not read">
            The message was dropped: {detail()}.
          </Notice>
        )}
      </Show>
      <div class={[styles.body, selected() !== null && styles.withDetail]}>
        <div class={styles.listPane}>
          <Switch>
            <Match when={logs.state().kind === "loading"}>
              <div class={styles.center}>
                <Spinner label="Loading log lines" />
              </div>
            </Match>
            <Match when={failed()}>
              {(f) => <Failure {...explainFailure(f().error)} onRetry={logs.retry} />}
            </Match>
            <Match when={refused()}>
              {(r) => <Failure title={r().error.message} detail={r().error.fix ?? ""} onRetry={logs.retry} />}
            </Match>
            <Match when={stream()}>
              {(s) => (
                <>
                  <StatusBar stream={s()} view={view()} live={logs.live()} pause={logs.pause()} onPause={logs.pauseTail} onResume={showNew} />
                  <Show
                    when={s().rows.length > 0 || s().pending.length > 0}
                    fallback={<Empty view={view()} live={logs.live()} installHref={installPath(project())} onChange={change} />}
                  >
                    <LogList
                      rows={s().rows}
                      older={s().older}
                      pending={s().pending.length}
                      selectedKey={selectedKey()}
                      onOpen={setSelected}
                      onScroll={(offset) => logs.scrolled(offset, ROW_HEIGHT)}
                      onLoadOlder={logs.loadOlder}
                      onShowNew={showNew}
                      bindScroller={(fn) => (scrollTop = fn)}
                    />
                  </Show>
                </>
              )}
            </Match>
          </Switch>
        </div>
        <Show when={selected()}>
          {(line) => (
            <LogDetail
              line={line()}
              onClose={() => setSelected(null)}
              onFilter={(field, op, value) => change({ filters: addFilter(view().filters, { field, op, value }) })}
            />
          )}
        </Show>
      </div>
    </section>
  );
}

function Failure(props: { title: string; detail: string; onRetry: () => void }) {
  return (
    <div class={styles.failure}>
      <Notice tone="danger" title={props.title}>
        {props.detail}
      </Notice>
      <div>
        <Button variant="primary" onClick={() => props.onRetry()}>
          Try again
        </Button>
      </div>
    </div>
  );
}

function liveText(live: Live, pause: Pause, waiting: number): string {
  switch (live.kind) {
    case "off":
      return "";
    case "connecting":
      return "Connecting the live tail";
    case "open":
      if (pause === null) return "Live";
      return `Paused, ${count.format(waiting)} new ${waiting === 1 ? "line" : "lines"} waiting`;
    case "retrying": {
      const seconds = Math.round(live.delayMs / 1000);
      const why = live.reason ? `: ${live.reason}` : live.opened ? "" : ". The API refused the live tail or did not answer";
      return `Live tail ${live.opened ? "disconnected" : "could not connect"}${why}. Retrying in ${seconds} s (attempt ${live.attempt})`;
    }
    default: {
      const exhaustive: never = live;
      return exhaustive;
    }
  }
}

function StatusBar(props: { stream: Stream; view: LogView; live: Live; pause: Pause; onPause: () => void; onResume: () => void }) {
  const lines = () => props.stream.rows.length;
  const text = createMemo(() => liveText(props.live, props.pause, props.stream.pending.length));
  // Announces changes of state only. The counters change every frame and stay out of the live region.
  const announcement = createMemo(() => (props.live.kind === "open" ? (props.pause === null ? "Live tail on" : "Live tail paused") : text()));
  return (
    <div class={styles.status}>
      <Show when={lines() > 0}>
        <p class={styles.counts}>
          {count.format(lines())} {lines() === 1 ? "line" : "lines"}, newest first
        </p>
      </Show>
      <Show when={props.live.kind !== "off"}>
        <p class={[styles.live, props.live.kind === "open" && props.pause === null && styles.liveOn, props.live.kind === "retrying" && styles.liveBad]}>
          <span class={styles.liveDot} aria-hidden="true" />
          <span>{text()}</span>
          <Show when={props.live.kind === "open" && props.pause === null}>
            <span class={styles.received}>{count.format(props.stream.received)} new lines received</span>
          </Show>
        </p>
        <Show when={props.live.kind === "open"}>
          <Show
            when={props.pause === null}
            fallback={
              <Button size="sm" onClick={() => props.onResume()}>
                Resume
              </Button>
            }
          >
            <Button size="sm" onClick={() => props.onPause()}>
              Pause
            </Button>
          </Show>
        </Show>
      </Show>
      <p class="sr-only" role="status">
        {announcement()}
      </p>
    </div>
  );
}

function rangeLabel(view: LogView): string {
  const preset = view.range.kind === "relative" ? findPreset(view.range.preset) : undefined;
  return preset ? `the ${preset.label.toLowerCase()}` : "this range";
}

function Empty(props: { view: LogView; live: Live; installHref: string; onChange: (next: Partial<LogView>) => void }) {
  const narrowed = () => props.view.text.trim() !== "" || props.view.filters.length > 0;
  return (
    <div class={styles.empty}>
      <Icon svg={logsIcon} class={styles.emptyIcon} />
      <Switch>
        <Match when={narrowed()}>
          <p class={styles.emptyTitle}>No lines match in {rangeLabel(props.view)}</p>
          <p class={styles.emptyText}>
            <Show when={props.view.text.trim()}>{(text) => <>The search “{text()}” matches whole words. </>}</Show>
            <Show when={props.view.filters.length > 0}>
              {props.view.filters.length} {props.view.filters.length === 1 ? "filter" : "filters"} also narrow the lines.
            </Show>
          </p>
          <div class={styles.emptyActions}>
            <Show when={props.view.text.trim()}>
              <Button size="sm" onClick={() => props.onChange({ text: "" })}>
                Clear the search
              </Button>
            </Show>
            <Show when={props.view.filters.length > 0}>
              <Button size="sm" onClick={() => props.onChange({ filters: [] })}>
                Clear the filters
              </Button>
            </Show>
          </div>
        </Match>
        <Match when={props.live.kind !== "off"}>
          <p class={styles.emptyTitle}>Waiting for new lines</p>
          <p class={styles.emptyText}>Nothing arrived in {rangeLabel(props.view)}. New lines appear here as Bind receives them.</p>
        </Match>
        <Match when={true}>
          <p class={styles.emptyTitle}>No log lines in {rangeLabel(props.view)}</p>
          <p class={styles.emptyText}>Widen the time range, turn on live tail, or install the SDK to send your first log.</p>
          <div class={styles.emptyActions}>
            <a class={buttonClass({ size: "sm" })} href={props.installHref}>
              Install the SDK
            </a>
          </div>
        </Match>
      </Switch>
    </div>
  );
}
