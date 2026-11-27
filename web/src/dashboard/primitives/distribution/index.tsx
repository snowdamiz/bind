import { For } from "solid-js";
import type { EChartsOption } from "echarts";
import { Chart } from "../../charts/chart";
import { formatNumber, type NumberFormat } from "../../charts/format";
import styles from "./distribution.module.css";

export type DistributionData = {
  buckets: readonly { lower: number; upper: number; count: number }[];
  quantiles: readonly { percentile: number; value: number }[];
};

export type DistributionState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; data: DistributionData; message: string }
  | { kind: "stale"; data: DistributionData; lastFetched: string }
  | { kind: "ready"; data: DistributionData };

export type DistributionProps = {
  title: string;
  field: string;
  format?: NumberFormat;
  state: DistributionState;
};

function Histogram(props: { data: DistributionData; field: string; format: NumberFormat }) {
  const interval = (bucket: DistributionData["buckets"][number]) =>
    `${formatNumber(bucket.lower, props.format)} – ${formatNumber(bucket.upper, props.format)}`;
  const total = () => props.data.buckets.reduce((sum, bucket) => sum + bucket.count, 0);
  const option = (): EChartsOption => ({
    grid: { left: 58, right: 20, top: 24, bottom: 48 },
    xAxis: {
      type: "category",
      data: props.data.buckets.map(interval),
      axisLabel: { rotate: 25, hideOverlap: true },
      name: props.field,
      nameLocation: "middle",
      nameGap: 36,
    },
    yAxis: { type: "value", min: 0, minInterval: 1 },
    tooltip: { trigger: "axis" },
    series: [{
      type: "bar", name: "Observations", barCategoryGap: "4%",
      data: props.data.buckets.map(bucket => bucket.count),
    }],
  });

  return (
    <>
      <div class={styles.summary}>
        <span>{formatNumber(total())} observations</span>
        <dl class={styles.quantiles}>
          <For each={props.data.quantiles}>{quantile =>
            <div><dt>p{formatNumber(quantile.percentile)}</dt><dd>{formatNumber(quantile.value, props.format)}</dd></div>
          }</For>
        </dl>
      </div>
      <div class={styles.plot}>
        <Chart label={`${props.field} histogram`} description={props.data.buckets.map(bucket => `${interval(bucket)}: ${formatNumber(bucket.count)} observations`).join("; ")} option={option()} format="number" />
      </div>
    </>
  );
}

export function Distribution(props: DistributionProps) {
  const content = () => {
    const state = props.state;
    switch (state.kind) {
      case "loading": return <div class={styles.message} role="status">Loading distribution…</div>;
      case "empty": return <div class={styles.message} role="status"><strong>No matching observations</strong><p>{state.filter}</p></div>;
      case "error": return <div class={styles.message} role="alert"><strong>Could not load distribution</strong><p>{state.message}</p></div>;
      case "ready":
      case "partial":
      case "stale": return <>
        {state.kind === "partial" && <p class={styles.notice} role="status">Partial data · {state.message}</p>}
        {state.kind === "stale" && <p class={styles.notice} role="status">Stale data · Last fetched {state.lastFetched}</p>}
        <Histogram data={state.data} field={props.field} format={props.format ?? "number"} />
      </>;
    }
  };
  return <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
    <h2 class={styles.title}>{props.title}</h2>
    {content()}
  </section>;
}
