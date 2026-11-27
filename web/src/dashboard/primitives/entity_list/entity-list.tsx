import { For, Show } from "solid-js";
import { formatNumber, type NumberFormat } from "../../charts/format";
import type { EntityRef } from "../../controls/query-ir.ts";
import styles from "./entity-list.module.css";

export type EntityKind = EntityRef;

export type EntityColumn = {
  measure: string;
  label: string;
  format: NumberFormat;
};

export type EntityRow = {
  id: string;
  rank: number;
  measures: Readonly<Record<string, EntityValue>>;
  previous?: Readonly<Record<string, EntityValue>>;
};

export type EntityValue = number | bigint | string | null;

export type EntityListConfig = {
  entity: EntityKind;
  columns: readonly EntityColumn[];
  row_link: "entity_timeline" | null;
};

export type EntityListState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; rows: readonly EntityRow[]; message: string }
  | { kind: "stale"; rows: readonly EntityRow[]; fetchedAt: string }
  | { kind: "ready"; rows: readonly EntityRow[] };

export type EntityListProps = {
  title: string;
  config: EntityListConfig;
  state: EntityListState;
  // The project-scoped caller supplies a destination only for authorized entities.
  authorizedEntityHref: (entity: EntityKind, id: string) => string | null;
};

function rows(state: EntityListState): readonly EntityRow[] {
  switch (state.kind) {
    case "loading":
    case "empty":
    case "error": return [];
    case "partial":
    case "stale":
    case "ready": return state.rows;
  }
}

function status(state: EntityListState): string | null {
  switch (state.kind) {
    case "loading": return "Loading ranked entities…";
    case "empty": return "No entities match " + state.filter + ".";
    case "error": return state.message;
    case "partial": return "Partial data · " + state.message;
    case "stale": return "Stale data · Last fetched " + state.fetchedAt;
    case "ready": return null;
  }
}

export function EntityList(props: EntityListProps) {
  const label = () => props.config.entity === "account" ? "Account" : props.config.entity === "actor" ? "Actor" : "Entity";
  const ranked = () => rows(props.state).slice().sort((a, b) => a.rank - b.rank);
  const hasResults = () => ["ready", "partial", "stale"].includes(props.state.kind);
  return (
    <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <header class={styles.header}>
        <h2>{props.title}</h2>
        <Show when={hasResults()}>
          <span class={styles.count}>{ranked().length} {label().toLowerCase()}{ranked().length === 1 ? "" : "s"}</span>
        </Show>
      </header>
      <Show when={status(props.state)}>
        {(message) => <p class={styles.notice} data-state={props.state.kind} role={props.state.kind === "error" ? "alert" : "status"}>{message()}</p>}
      </Show>
      <Show when={hasResults()}>
        <div class={styles.scroll} tabindex="0" role="region" aria-label={label() + " rankings"}>
          <table class={styles.table}>
            <thead>
              <tr>
                <th scope="col" class={styles.rank}>Rank</th>
                <th scope="col">{label()}</th>
                <For each={props.config.columns}>{column => <th scope="col" class={styles.metric}>{column.label}</th>}</For>
              </tr>
            </thead>
            <tbody>
              <For each={ranked()}>{row => {
                const href = () => props.config.row_link === "entity_timeline"
                  ? props.authorizedEntityHref(props.config.entity, row.id)
                  : null;
                return (
                  <tr>
                    <td class={styles.rank}>{row.rank}</td>
                    <th scope="row" class={styles.entity}>
                      <Show when={href()} fallback={<span>{row.id}</span>}>
                        {destination => <a href={destination()}>{row.id}</a>}
                      </Show>
                    </th>
                    <For each={props.config.columns}>{column => {
                      const value = () => row.measures[column.measure];
                      return <td class={styles.metric}>
                        {formatValue(value(), column.format)}
                        <Show when={row.previous && Object.hasOwn(row.previous, column.measure)}>
                          <small class={styles.previous}>Previous {formatValue(row.previous?.[column.measure], column.format)}</small>
                        </Show>
                      </td>;
                    }}</For>
                  </tr>
                );
              }}</For>
            </tbody>
          </table>
          <Show when={ranked().length === 0}><p class={styles.notice}>No ranked entities available.</p></Show>
        </div>
      </Show>
    </section>
  );
}

function formatValue(value: EntityValue | undefined, format: NumberFormat) {
  return typeof value === "string" ? value : formatNumber(value ?? NaN, format);
}
