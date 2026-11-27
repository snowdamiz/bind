import { For } from "solid-js";
import { Chart } from "../../charts/chart";
import { formatNumber } from "../../charts/format";
import styles from "./funnel.module.css";

export type FunnelStep = { label: string; count: number };
export type FunnelSteps = readonly [FunnelStep, ...FunnelStep[]];
export type FunnelData =
  | { kind: "total"; steps: FunnelSteps }
  | { kind: "breakdown"; field: string; groups: readonly [{ label: string; steps: FunnelSteps }, ...{ label: string; steps: FunnelSteps }[]] };
export type FunnelState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; data: FunnelData; message: string }
  | { kind: "stale"; data: FunnelData; lastFetched: string }
  | { kind: "ready"; data: FunnelData; previous?: FunnelData | null }
  | { kind: "ready"; data: null; previous: FunnelData };

export type FunnelProps = { title: string; window: string; state: FunnelState };

function conversion(count: number, prior: FunnelStep | undefined): string {
  if (!prior) return "Entry step";
  return prior.count === 0
    ? "Not applicable (zero prior)"
    : formatNumber(count / prior.count, "percent") + " of previous";
}

function Steps(props: { steps: FunnelSteps; label: string }) {
  return (
    <div class={styles.steps}>
      <div class={styles.graph}>
        <Chart label={props.label} description={props.steps.map((step, i) =>
          step.label + ": " + formatNumber(step.count) + ", " + conversion(step.count, props.steps[i - 1])).join("; ")}
          option={{
            series: [{
              type: "funnel", sort: "none", left: "4%", width: "92%", top: 4, bottom: 4,
              min: 0, max: Math.max(1, ...props.steps.map(step => step.count)),
              minSize: "0%", maxSize: "100%", gap: 3,
              label: { show: false }, labelLine: { show: false },
              data: props.steps.map((step, i) => ({ name: (i + 1) + ". " + step.label, value: step.count })),
            }],
            tooltip: { trigger: "item" },
          }} />
      </div>
      <ol class={styles.list}>
        <For each={props.steps}>{(step, i) => (
          <li>
            <span class={styles.stepName}>{i() + 1}. {step.label}</span>
            <strong>{formatNumber(step.count)}</strong>
            <span class={styles.conversion}>{conversion(step.count, props.steps[i() - 1])}</span>
          </li>
        )}</For>
      </ol>
    </div>
  );
}

function Data(props: { data: FunnelData; title: string }) {
  return <>{(() => {
  if (props.data.kind === "total") return <Steps steps={props.data.steps} label={props.title} />;
  const data = props.data;
  return (
    <div class={styles.groups}>
      <p class={styles.meta}>Breakdown by {data.field}</p>
      <For each={data.groups}>{group => (
        <section class={styles.group} aria-label={group.label}>
          <h3>{group.label}</h3>
          <Steps steps={group.steps} label={props.title + " — " + group.label} />
        </section>
      )}</For>
    </div>
  );
  })()}</>;
}

function Content(props: { state: FunnelState; title: string }) {
  return <>{(() => {
  const state = props.state;
  switch (state.kind) {
    case "loading": return <p class={styles.notice} role="status">Loading funnel…</p>;
    case "empty": return <p class={styles.notice} role="status">No actors reached the first step with {state.filter}.</p>;
    case "error": return <p class={styles.error} role="alert">Could not load funnel. {state.message}</p>;
    case "partial": return <><p class={styles.warning} role="status">Partial data: {state.message}</p><Data data={state.data} title={props.title} /></>;
    case "stale": return <><p class={styles.warning} role="status">Stale data · Last fetched {state.lastFetched}</p><Data data={state.data} title={props.title} /></>;
    case "ready": return <>
      {state.data ? <Data data={state.data} title={props.title} />
        : <p class={styles.notice} role="status">No entries in the current period.</p>}
      {state.previous && <section aria-label="Previous funnel">
        <h3>Previous period</h3>
        <Data data={state.previous} title={props.title + " previous period"} />
      </section>}
      {state.previous === null && <p class={styles.notice}>No entries in the previous period.</p>}
    </>;
  }
  })()}</>;
}

export function Funnel(props: FunnelProps) {
  return (
    <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <header><h2>{props.title}</h2><p class={styles.meta}>Conversion window · {props.window}</p></header>
      <Content state={props.state} title={props.title} />
    </section>
  );
}
