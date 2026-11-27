import { createMemo, For, Show } from "solid-js";
import { compareLines, lineKey, type LogLine, type LogCursor } from "../../../api/logs";
import { severityBand } from "../../../lib/severity";
import { formatInstant } from "../../../logs/time";
import { Button } from "../../../ui/button";
import styles from "./log-stream.module.css";

export type LogColumn = "timestamp" | "severity" | "service" | "env" | "release" | "event" | "body";
export type LogStreamConfig = {
  columns?: readonly LogColumn[];
  live?: boolean;
  wrap?: boolean;
};

type Page = { rows: readonly LogLine[]; next: LogCursor | null };
export type LogStreamState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | ({ kind: "partial"; message: string } & Page)
  | ({ kind: "stale"; fetchedAt: string } & Page)
  | ({ kind: "ready" } & Page);

type Props = {
  title: string;
  config: LogStreamConfig;
  state: LogStreamState;
  onLoadOlder?: (cursor: LogCursor) => void;
  loadingOlder?: boolean;
};

const defaults: readonly LogColumn[] = ["timestamp", "severity", "service", "body"];
const labels: Record<LogColumn, string> = {
  timestamp: "Time (UTC)", severity: "Level", service: "Service",
  env: "Environment", release: "Release", event: "Event", body: "Message",
};

function Cell(props: { column: LogColumn; line: LogLine }) {
  switch (props.column) {
    case "timestamp": return <time datetime={formatInstant(props.line.tsNs)}>{formatInstant(props.line.tsNs)}</time>;
    case "severity": {
      const band = () => severityBand(props.line.severity);
      return <span class={[styles.badge, styles[band().slug]]}>{band().label}</span>;
    }
    case "service": return props.line.service;
    case "env": return props.line.env;
    case "release": return props.line.release;
    case "event": return props.line.eventId === "0" ? "—" : props.line.eventId;
    case "body": return props.line.body;
  }
}

function notice(state: LogStreamState): string | undefined {
  switch (state.kind) {
    case "loading": return "Loading matching logs…";
    case "empty": return `No matching logs. Filter: ${state.filter}`;
    case "error": return state.message;
    case "partial": return `Partial data — ${state.message}`;
    case "stale": return `Stale data — last fetched ${state.fetchedAt}`;
    case "ready": return undefined;
  }
}

export function LogStream(props: Props) {
  const columns = () => props.config.columns ?? defaults;
  const page = () => "rows" in props.state ? props.state : undefined;
  const rows = createMemo(() => [...(page()?.rows ?? [])].sort(compareLines));
  const cursor = () => page()?.next ?? null;
  return (
    <section class={styles.panel} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <header class={styles.header}>
        <h2>{props.title}</h2>
        <span class={styles.mode}>{props.config.live ? "Live view" : "Historical"}</span>
      </header>
      <Show when={notice(props.state)}>
        <p class={[styles.notice, styles[props.state.kind]]} role={props.state.kind === "error" ? "alert" : "status"}>
          {notice(props.state)}
        </p>
      </Show>
      <Show when={page()}>
        <div class={styles.scroll} tabindex="0" role="region" aria-label="Matching log lines">
          <table class={[styles.table, props.config.wrap && styles.wrap]}>
            <thead><tr><For each={columns()}>{(column) => <th scope="col">{labels[column]}</th>}</For></tr></thead>
            <tbody>
              <For each={rows()}>{(line) => (
                <tr data-key={lineKey(line)}>
                  <For each={columns()}>{(column) => <td class={styles[column]}><Cell column={column} line={line} /></td>}</For>
                </tr>
              )}</For>
            </tbody>
          </table>
        </div>
        <footer class={styles.footer}>
          <span>{rows().length} {rows().length === 1 ? "line" : "lines"} shown · Newest first</span>
          <Show when={cursor() && props.onLoadOlder} fallback={<span>{cursor() ? "More lines available" : "End of range"}</span>}>
            <Button size="sm" disabled={props.loadingOlder} onClick={() => { const next = cursor(); if (next) props.onLoadOlder?.(next); }}>
              {props.loadingOlder ? "Loading older lines…" : "Load older lines"}
            </Button>
          </Show>
        </footer>
      </Show>
    </section>
  );
}
