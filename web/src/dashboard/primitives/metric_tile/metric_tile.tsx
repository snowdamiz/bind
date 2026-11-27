import { Chart } from "../../charts/chart";
import { formatNumber, type DecimalText, type NumberFormat } from "../../charts/format";
import type { EChartsOption } from "echarts";
import styles from "./metric_tile.module.css";

export type MetricTileConfig = {
  format: NumberFormat;
  compare: "previous_period" | "none";
  good_direction: "up" | "down" | "neutral";
};

type MetricNumber = number | bigint | DecimalText;
type PeriodComparison =
  | { kind: "available"; value: MetricNumber }
  | { kind: "unavailable" };

type MetricValue = {
  value: MetricNumber;
  previous: PeriodComparison;
};

export type MetricResult =
  | (MetricValue & { kind: "scalar" })
  | (MetricValue & { kind: "series"; points: readonly { label: string; value: number | null }[] });

export type MetricTileState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; result: MetricResult; message: string }
  | { kind: "stale"; result: MetricResult; lastFetched: string }
  | { kind: "ready"; result: MetricResult };

export type MetricTileProps = { title: string; config: MetricTileConfig; state: MetricTileState };

function Comparison(props: { result: MetricResult; config: MetricTileConfig }) {
  const previous = () => props.result.previous;
  const difference = () => {
    const period = previous();
    if (period.kind !== "available") return null;
    const { value } = props.result;
    return typeof value === "bigint" && typeof period.value === "bigint"
      ? Number(value - period.value) : Number(value) - Number(period.value);
  };
  const change = () => {
    const period = previous();
    const delta = difference();
    if (period.kind !== "available" || delta === null) return "No previous period data";
    if (Number(period.value) === 0) {
      return delta === 0 ? "No change" : formatNumber(delta, props.config.format) + " from zero";
    }
    return (delta > 0 ? "+" : "") + formatNumber(delta / Math.abs(Number(period.value)), "percent");
  };
  const direction = () => {
    const delta = difference();
    const good = props.config.good_direction;
    if (delta === null || delta === 0 || good === "neutral") return "neutral";
    return (delta > 0) === (good === "up") ? "favorable" : "unfavorable";
  };
  return (
    <div class={styles.comparison}>
      <span class={styles.delta} data-direction={direction()}>
        {change()}{direction() === "favorable" ? " · Improved" : direction() === "unfavorable" ? " · Worsened" : ""}
      </span>
      <span>vs. previous period</span>
    </div>
  );
}

function Sparkline(props: { result: Extract<MetricResult, { kind: "series" }>; format: NumberFormat; title: string }) {
  const option = (): EChartsOption => ({
    grid: { left: 4, right: 4, top: 5, bottom: 5 },
    xAxis: { type: "category", show: false, boundaryGap: false, data: props.result.points.map(p => p.label) },
    yAxis: { type: "value", show: false, scale: true },
    series: [{ type: "line", showSymbol: props.result.points.length === 1 || props.result.points.some(p => p.value === null), symbolSize: 5,
      connectNulls: false, data: props.result.points.map(p => p.value), lineStyle: { width: 2 } }],
  });
  return (
    <div class={styles.sparkline}>
      <Chart label={props.title + " trend"} format={props.format}
        description={props.result.points.map(p => p.label + ": " + (p.value === null ? "No data" : formatNumber(p.value, props.format))).join("; ")}
        option={option()} />
    </div>
  );
}

function MetricData(props: { result: MetricResult; config: MetricTileConfig; title: string }) {
  return (
    <>
      <div class={styles.value}>{formatNumber(props.result.value, props.config.format)}</div>
      {props.config.compare === "previous_period" && <Comparison result={props.result} config={props.config} />}
      {props.result.kind === "series" && props.result.points.some(p => p.value !== null) &&
        <Sparkline result={props.result} format={props.config.format} title={props.title} />}
    </>
  );
}

export function MetricTile(props: MetricTileProps) {
  const content = () => {
    const state = props.state;
    switch (state.kind) {
      case "loading": return <p class={styles.notice} role="status">Loading metric…</p>;
      case "empty": return <p class={styles.notice}>No matching data for {state.filter}.</p>;
      case "error": return <p class={styles.error} role="alert">{state.message}</p>;
      case "partial": return <>
        <p class={styles.warning} role="status">Partial data · {state.message}</p>
        <MetricData result={state.result} config={props.config} title={props.title} />
      </>;
      case "stale": return <>
        <p class={styles.warning} role="status">Stale data · Last fetched {state.lastFetched}</p>
        <MetricData result={state.result} config={props.config} title={props.title} />
      </>;
      case "ready": return <MetricData result={state.result} config={props.config} title={props.title} />;
      default: {
        const exhaustive: never = state;
        return exhaustive;
      }
    }
  };
  return (
    <article class={styles.tile} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <h2 class={styles.title}>{props.title}</h2>
      {content()}
    </article>
  );
}
