import { createMemo } from "solid-js";
import { Chart, ChartDrillLinks, type ChartDrillLink } from "../../charts/chart";
import { formatNumber, type NumberFormat } from "../../charts/format";
import type { EChartsOption } from "echarts";
import styles from "./bar.module.css";

export type BarItem = { label: string; value: number; drillDown?: ChartDrillLink };
export type BarData = {
  items: readonly BarItem[];
  other: { value: number } | null;
};
export type BarState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; data: BarData; reason: string }
  | { kind: "stale"; data: BarData; lastFetched: string }
  | { kind: "ready"; data: BarData };

export type BarProps = {
  title: string;
  orientation: "horizontal" | "vertical";
  format: NumberFormat;
  state: BarState;
};

function Breakdown(props: Pick<BarProps, "title" | "orientation" | "format"> & { data: BarData }) {
  const items = createMemo<readonly BarItem[]>(() => props.data.other === null
    ? props.data.items
    : [...props.data.items, { label: "Other (remaining)", value: props.data.other.value }]);
  const targets = createMemo(() => items().some((item) => item.drillDown)
    ? [items().map((item) => item.drillDown)] : undefined);
  const option = (): EChartsOption => {
    const horizontal = props.orientation === "horizontal";
    const category = {
      type: "category" as const,
      data: items().map(item => item.label),
      inverse: horizontal,
      axisLabel: { interval: 0, overflow: "truncate" as const, width: 112 },
    };
    const value = { type: "value" as const };
    return {
      grid: { left: horizontal ? 128 : 64, right: 24, top: 20, bottom: 42 },
      xAxis: horizontal ? value : category,
      yAxis: horizontal ? category : value,
      tooltip: { trigger: "axis" },
      series: [{
        type: "bar",
        data: items().map((item) => item.drillDown ? { value: item.value, cursor: "pointer" } : item.value),
        ...(targets() ? { cursor: "default" } : {}),
        barMaxWidth: 32,
      }],
    };
  };
  return (
    <>
      <div class={styles.plot}>
        <Chart label={props.title} description={items().map(item => `${item.label}: ${formatNumber(item.value, props.format)}`).join("; ")}
          option={option()} format={props.format} drillDown={targets()} />
      </div>
      <ChartDrillLinks targets={targets()} />
    </>
  );
}

export function Bar(props: BarProps) {
  const body = () => {
    const state = props.state;
    switch (state.kind) {
      case "loading":
        return <div class={styles.placeholder} role="status">Loading breakdown…</div>;
      case "empty":
        return <div class={styles.placeholder} role="status"><strong>No matching data</strong><span>{state.filter}</span></div>;
      case "error":
        return <div class={styles.placeholder} role="alert"><strong>Could not load breakdown</strong><span>{state.message}</span></div>;
      case "partial":
      case "stale":
      case "ready":
        return <>
          {state.kind === "partial" && <p class={styles.notice} role="status">Partial data · {state.reason}</p>}
          {state.kind === "stale" && <p class={styles.notice} role="status">Stale data · Last fetched {state.lastFetched}</p>}
          <Breakdown title={props.title} orientation={props.orientation} format={props.format} data={state.data} />
        </>;
    }
  };
  return <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
    <h2>{props.title}</h2>
    {body()}
  </section>;
}
