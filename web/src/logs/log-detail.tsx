import { createMemo, For, onSettled, Show } from "solid-js";
import xIcon from "lucide-static/icons/x.svg?raw";
import type { LogLine } from "../api/logs.ts";
import { severityBand } from "../lib/severity.ts";
import { Button } from "../ui/button.tsx";
import { CodeBlock } from "../ui/code-block.tsx";
import { Icon } from "../ui/icon.tsx";
import { FIELD_LABELS, type TextField } from "./filters.ts";
import { formatInstant, nanosOfSecond, toDate } from "./time.ts";
import styles from "./log-detail.module.css";

const WHEN = new Intl.DateTimeFormat(undefined, {
  year: "numeric",
  month: "short",
  day: "numeric",
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
  hour12: false,
  timeZoneName: "short",
});

function localTime(ns: bigint): string {
  const parts = WHEN.formatToParts(toDate(ns));
  const zone = parts.find((part) => part.type === "timeZoneName")?.value ?? "";
  const rest = parts.filter((part) => part.type !== "timeZoneName").map((part) => part.value).join("").trim();
  return `${rest}.${nanosOfSecond(ns)} ${zone}`.trim();
}

function pretty(body: string): { text: string; json: boolean } {
  const trimmed = body.trim();
  if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return { text: body, json: false };
  try {
    return { text: JSON.stringify(JSON.parse(trimmed), null, 2), json: true };
  } catch {
    return { text: body, json: false };
  }
}

type Props = {
  line: LogLine;
  onClose: () => void;
  onFilter: (field: TextField, op: "eq" | "ne", value: string) => void;
};

export function LogDetail(props: Props) {
  let heading!: HTMLHeadingElement;
  const band = createMemo(() => severityBand(props.line.severity));
  const body = createMemo(() => pretty(props.line.body));
  const fields = createMemo(() =>
    (["service", "env", "release"] as const).map((field) => ({ field, value: props.line[field] })),
  );
  onSettled(() => heading.focus());

  return (
    <aside
      class={styles.panel}
      aria-labelledby="log-detail-title"
      onKeyDown={(event) => {
        if (event.key === "Escape") props.onClose();
      }}
    >
      <header class={styles.head}>
        <h2 id="log-detail-title" ref={heading} tabindex="-1">
          Log line
        </h2>
        <Button variant="ghost" size="sm" aria-label="Close the log line" onClick={() => props.onClose()}>
          <Icon svg={xIcon} />
        </Button>
      </header>
      <dl class={styles.facts}>
        <div>
          <dt>Time</dt>
          <dd>
            <time datetime={formatInstant(props.line.tsNs)}>{localTime(props.line.tsNs)}</time>
            <span class={styles.utc}>{formatInstant(props.line.tsNs)}</span>
          </dd>
        </div>
        <div>
          <dt>Level</dt>
          <dd>
            {band().label} <span class={styles.muted}>({props.line.severity})</span>
          </dd>
        </div>
        <For each={fields()}>
          {(item) => (
            <div>
              <dt>{FIELD_LABELS[item.field]}</dt>
              <dd class={styles.filterable}>
                <span class={styles.value}>{item.value || "Not set"}</span>
                <span class={styles.actions}>
                  <Button size="sm" variant="ghost" onClick={() => props.onFilter(item.field, "eq", item.value)}>
                    Only this
                  </Button>
                  <Button size="sm" variant="ghost" onClick={() => props.onFilter(item.field, "ne", item.value)}>
                    Exclude
                  </Button>
                </span>
              </dd>
            </div>
          )}
        </For>
        <div>
          <dt>Template</dt>
          <dd class={styles.mono}>{props.line.templateId}</dd>
        </div>
        <div>
          <dt>Event</dt>
          <dd class={styles.mono}>{props.line.eventId === "0" ? "None" : props.line.eventId}</dd>
        </div>
        <div>
          <dt>Record sequence</dt>
          <dd class={styles.mono}>{props.line.recSeq.toString()}</dd>
        </div>
      </dl>
      <Show when={body()}>{(b) => <CodeBlock label={b().json ? "Body as JSON" : "Body"} code={b().text} />}</Show>
    </aside>
  );
}
