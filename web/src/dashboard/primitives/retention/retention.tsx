import { For } from "solid-js";
import { formatNumber } from "../../charts/format";
import styles from "./retention.module.css";

export type RetentionConfig = {
  period: "hour" | "day" | "week" | "month";
  entity?: "actors" | "accounts" | "entities";
  periods_shown: number;
};

export type RetentionCohort = {
  label: string;
  /** Fractions of the initial cohort, indexed from period zero. Null is unobserved. */
  values: readonly (number | null)[];
};

export type RetentionState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "ready"; cohorts: readonly RetentionCohort[]; previous?: readonly RetentionCohort[] }
  | { kind: "partial"; cohorts: readonly RetentionCohort[]; message: string }
  | { kind: "stale"; cohorts: readonly RetentionCohort[]; fetchedAt: string };

type DataState = Extract<RetentionState, { cohorts: readonly RetentionCohort[] }>;

function cell(value: number | null | undefined) {
  if (value == null || !Number.isFinite(value) || value < 0 || value > 1) {
    return { label: "—", band: "missing", description: "Not available" };
  }
  const band = value === 0 ? "zero" : value <= 0.25 ? "low" : value <= 0.5 ? "medium" : value <= 0.75 ? "high" : "highest";
  return { label: formatNumber(value, "percent"), band, description: undefined };
}

function CohortTable(props: { config: RetentionConfig; cohorts: readonly RetentionCohort[]; previous?: boolean }) {
  const periods = () => Array.from({ length: Math.max(0, Math.floor(props.config.periods_shown)) }, (_, index) => index);
  return (
    <>
      <div class={styles.scroll} role="region" aria-label={props.previous ? "Previous retention cohort grid" : "Retention cohort grid"} tabindex="0">
        <table class={styles.table}>
          <caption>{props.previous ? "Previous period · " : ""}Returning {props.config.entity ?? "actors"} by {props.config.period}</caption>
          <thead>
            <tr>
              <th scope="col">Cohort</th>
              <For each={periods()}>{period => <th scope="col">{props.config.period} {period}</th>}</For>
            </tr>
          </thead>
          <tbody>
            <For each={props.cohorts}>{cohort =>
              <tr>
                <th scope="row">{cohort.label}</th>
                <For each={periods()}>{period => {
                  const entry = () => cell(cohort.values[period]);
                  return <td data-band={entry().band} aria-label={entry().description}>{entry().label}</td>;
                }}</For>
              </tr>
            }</For>
          </tbody>
        </table>
      </div>
      <p class={styles.legend}>Higher retention has a deeper tint. — Not available.</p>
    </>
  );
}

function WithData(props: { config: RetentionConfig; state: DataState }) {
  return (
    <>
      {props.state.kind === "partial" && <p class={styles.notice} role="status">Partial data · {props.state.message}</p>}
      {props.state.kind === "stale" && <p class={styles.notice} role="status">Stale data · Last fetched {props.state.fetchedAt}</p>}
      {props.state.cohorts.length > 0
        ? <CohortTable config={props.config} cohorts={props.state.cohorts} />
        : <p class={styles.placeholder}>No cohorts in the current period.</p>}
      {props.state.kind === "ready" && props.state.previous
        && (props.state.previous.length > 0
          ? <CohortTable config={props.config} cohorts={props.state.previous} previous />
          : <p class={styles.placeholder}>No cohorts in the previous period.</p>)}
    </>
  );
}

export function Retention(props: { title: string; config: RetentionConfig; state: RetentionState }) {
  return (
    <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <h2>{props.title}</h2>
      {(() => {
        const state = props.state;
        switch (state.kind) {
          case "loading": return <p class={styles.placeholder} role="status">Loading cohorts…</p>;
          case "empty": return <p class={styles.placeholder} role="status">No cohorts match {state.filter}.</p>;
          case "error": return <p class={styles.error} role="alert">Could not load retention. {state.message}</p>;
          case "partial":
          case "stale":
          case "ready": return <WithData config={props.config} state={state} />;
        }
      })()}
    </section>
  );
}
