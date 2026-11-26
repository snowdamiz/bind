import { createMemo, onSettled, Show, Switch, Match } from "solid-js";
import type { JSX } from "@solidjs/web";
import { Virtualizer, type CustomContainerComponentProps, type CustomItemComponentProps, type VirtualizerHandle } from "virtua/solid";
import arrowUpIcon from "lucide-static/icons/arrow-up.svg?raw";
import { lineKey, type LogLine } from "../api/logs.ts";
import { explainFailure } from "../pages/failure.tsx";
import { severityBand } from "../lib/severity.ts";
import { Button } from "../ui/button.tsx";
import { Icon } from "../ui/icon.tsx";
import { Spinner } from "../ui/spinner.tsx";
import { ROW_CAP, type Older } from "./stream.ts";
import { OlderPageRefused } from "./use-log-stream.ts";
import { toDate } from "./time.ts";
import styles from "./log-list.module.css";

export const ROW_HEIGHT = 30;
const PREVIEW_CHARS = 400;
const LOAD_AHEAD_PX = ROW_HEIGHT * 20;

const CLOCK = new Intl.DateTimeFormat(undefined, {
  month: "short",
  day: "2-digit",
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
  fractionalSecondDigits: 3,
  hour12: false,
});

// Built from parts, since engines join the date and the time differently ("Nov 26, 16:47" or "Nov 26 at 16:47").
function clock(ns: bigint): { day: string; time: string } {
  const part: Partial<Record<Intl.DateTimeFormatPartTypes, string>> = {};
  for (const { type, value } of CLOCK.formatToParts(toDate(ns))) part[type] = value;
  return { day: `${part.month} ${part.day}`, time: `${part.hour}:${part.minute}:${part.second}.${part.fractionalSecond}` };
}

const count = new Intl.NumberFormat();

function preview(body: string): string {
  return body.slice(0, PREVIEW_CHARS).replace(/\s+/g, " ");
}

type Props = {
  rows: readonly LogLine[];
  older: Older;
  pending: number;
  selectedKey: string | null;
  onOpen: (line: LogLine) => void;
  onScroll: (offset: number) => void;
  onLoadOlder: () => void;
  onShowNew: () => void;
  bindScroller: (scrollTop: () => void) => void;
};

export function LogList(props: Props) {
  let handle!: VirtualizerHandle;
  let scroller!: HTMLDivElement;
  let footer!: HTMLDivElement;
  const total = createMemo(() => props.rows.length);

  const Lines = (p: CustomContainerComponentProps) => (
    <div role="list" aria-label="Log lines" ref={p.ref as (el: HTMLDivElement) => void} style={p.style}>
      {p.children}
    </div>
  );
  const Item = (p: CustomItemComponentProps) => (
    <div role="listitem" ref={p.ref as (el: HTMLDivElement) => void} style={p.style} aria-posinset={p.index + 1} aria-setsize={total()}>
      {p.children}
    </div>
  );

  function nearEnd() {
    return handle.scrollOffset + handle.viewportSize >= handle.scrollSize - LOAD_AHEAD_PX;
  }

  onSettled(() => {
    props.bindScroller(() => handle.scrollTo(0));
    const observer = new IntersectionObserver(
      (entries) => {
        if (entries.some((entry) => entry.isIntersecting)) props.onLoadOlder();
      },
      { root: scroller, rootMargin: `${LOAD_AHEAD_PX}px 0px` },
    );
    observer.observe(footer);
    return () => observer.disconnect();
  });

  return (
    <div class={styles.frame}>
      <Show when={props.pending > 0}>
        <div class={styles.newLines}>
          <Button variant="primary" size="sm" onClick={() => props.onShowNew()}>
            <Icon svg={arrowUpIcon} />
            Show {count.format(props.pending)} new {props.pending === 1 ? "line" : "lines"}
          </Button>
        </div>
      </Show>
      <div class={styles.scroller} ref={scroller}>
        <Virtualizer
          ref={handle}
          data={props.rows}
          itemSize={ROW_HEIGHT}
          bufferSize={ROW_HEIGHT * 10}
          as={Lines}
          item={Item}
          onScroll={(offset) => {
            props.onScroll(offset);
            if (nearEnd()) props.onLoadOlder();
          }}
        >
          {(line) => <Row line={line} selected={props.selectedKey === lineKey(line)} onOpen={props.onOpen} />}
        </Virtualizer>
        <div class={styles.footer} ref={footer}>
          <Footer older={props.older} onLoadOlder={props.onLoadOlder} />
        </div>
      </div>
    </div>
  );
}

function Row(props: { line: LogLine; selected: boolean; onOpen: (line: LogLine) => void }) {
  const band = createMemo(() => severityBand(props.line.severity));
  const when = createMemo(() => clock(props.line.tsNs));
  return (
    <button
      type="button"
      class={[styles.row, props.selected && styles.selected]}
      aria-current={props.selected ? "true" : undefined}
      data-key={lineKey(props.line)}
      onClick={() => props.onOpen(props.line)}
    >
      <time class={styles.time}>
        <span class={styles.day}>{when().day} </span>
        {when().time}
      </time>
      <span class={[styles.level, styles[band().slug]]}>{band().label}</span>
      <span class={styles.service}>{props.line.service}</span>
      <span class={styles.body}>{preview(props.line.body)}</span>
    </button>
  );
}

function olderError(error: unknown): string {
  if (error instanceof OlderPageRefused) return `${error.body.message} ${error.body.fix ?? ""}`.trim();
  const explanation = explainFailure(error);
  return `${explanation.title}. ${explanation.detail}`;
}

function Footer(props: { older: Older; onLoadOlder: () => void }): JSX.Element {
  const failed = () => (props.older.kind === "failed" ? props.older : null);
  return (
    <Switch>
      <Match when={props.older.kind === "loading"}>
        <Spinner label="Loading older lines" />
      </Match>
      <Match when={props.older.kind === "more"}>
        <Button size="sm" variant="ghost" onClick={() => props.onLoadOlder()}>
          Load older lines
        </Button>
      </Match>
      <Match when={failed()}>
        {(f) => (
          <div class={styles.footerFailure}>
            <p role="alert">Older lines did not load. {olderError(f().error)}</p>
            <Button size="sm" onClick={() => props.onLoadOlder()}>
              Try again
            </Button>
          </div>
        )}
      </Match>
      <Match when={props.older.kind === "capped"}>
        <p class={styles.footerText}>
          This page holds the newest {count.format(ROW_CAP)} lines. Narrow the time range or add a filter to reach older ones.
        </p>
      </Match>
      <Match when={props.older.kind === "end"}>
        <p class={styles.footerText}>No older lines in this range.</p>
      </Match>
    </Switch>
  );
}
