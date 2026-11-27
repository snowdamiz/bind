import { For } from "solid-js";
import type { EntityRef } from "../../controls/query-ir.ts";
import styles from "./timeline.module.css";

export type EntityTimelineConfig = {
  entity: { kind: EntityRef; id: string };
  event_types: readonly { id: string; name: string }[];
  order?: "asc" | "desc";
};

export type TimelineEvent = {
  id: string;
  eventType: string;
  timestamp: string;
  summary: string;
};

type Events = readonly [TimelineEvent, ...TimelineEvent[]];

export type EntityTimelineState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; events: readonly TimelineEvent[]; reason: string }
  | { kind: "stale"; events: Events; fetchedAt: string }
  | { kind: "ready"; events: Events };

function timestampLabel(timestamp: string) {
  return new Date(timestamp).toISOString().replace("T", " ").replace("Z", " UTC");
}

export function EntityTimeline(props: {
  title: string;
  config: EntityTimelineConfig;
  state: EntityTimelineState;
}) {
  function events(rows: readonly TimelineEvent[]) {
    const ordered = () => props.config.order ? rows : rows.toSorted((a, b) =>
      Date.parse(a.timestamp) - Date.parse(b.timestamp) || a.id.localeCompare(b.id));
    return (
      <ol class={styles.events} aria-label="Events in time order">
        <For each={ordered()}>{(event) => (
          <li class={styles.event}>
            <time datetime={event.timestamp}>{timestampLabel(event.timestamp)}</time>
            <div class={styles.detail}>
              <strong>{props.config.event_types.find((type) => type.id === event.eventType)?.name ?? event.eventType}</strong>
              <p>{event.summary}</p>
              <span class={styles.identity}>{event.id}</span>
            </div>
          </li>
        )}</For>
      </ol>
    );
  }

  function content() {
    const state = props.state;
    switch (state.kind) {
      case "loading":
        return <p class={styles.message} role="status">Loading events…</p>;
      case "empty":
        return <div class={styles.message}><strong>No matching events</strong><p>Filtered by {state.filter}.</p></div>;
      case "error":
        return <div class={styles.error} role="alert"><strong>Could not load events</strong><p>{state.message}</p></div>;
      case "partial":
        return <><div class={styles.warning} role="status"><strong>Partial timeline</strong><p>{state.reason}</p></div>{state.events.length ? events(state.events) : <p class={styles.message}>No events available yet.</p>}</>;
      case "stale":
        return <><div class={styles.warning} role="status"><strong>Showing cached events</strong><p>Last fetched <time datetime={state.fetchedAt}>{timestampLabel(state.fetchedAt)}</time>.</p></div>{events(state.events)}</>;
      case "ready":
        return events(state.events);
    }
  }

  return (
    <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <header class={styles.header}>
        <h2>{props.title}</h2>
        <p class={styles.entity}>{props.config.entity.kind} <code>{props.config.entity.id}</code></p>
        <ul class={styles.types} aria-label="Requested event types">
          <For each={props.config.event_types}>{(type) => <li>{type.name}</li>}</For>
        </ul>
      </header>
      {content()}
    </section>
  );
}
