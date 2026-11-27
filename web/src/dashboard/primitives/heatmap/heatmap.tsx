import { createMemo, For, Match, Switch } from "solid-js";
import type { EChartsOption } from "echarts";
import { Chart } from "../../charts/chart";
import { formatNumber, type NumberFormat } from "../../charts/format";
import styles from "./heatmap.module.css";

export type HeatmapDimension = {
  field: string;
  label: string;
  values: readonly string[];
};

export type HeatmapData = {
  // The query adapter preserves breakdown order, including categories without observations.
  dimensions: readonly [HeatmapDimension, HeatmapDimension];
  rows: readonly { keys: readonly [string, string]; value: number | null }[];
};

export type HeatmapState =
  | { kind: "loading" }
  | { kind: "empty"; filter: string }
  | { kind: "error"; message: string }
  | { kind: "partial"; data: HeatmapData; reason: string }
  | { kind: "stale"; data: HeatmapData; fetchedAt: string }
  | { kind: "ready"; data: HeatmapData };

export type HeatmapProps = {
  title: string;
  config: { x: string; y: string; scale: "linear" | "log"; format: NumberFormat };
  state: HeatmapState;
};

type Matrix = {
  x: HeatmapDimension;
  y: HeatmapDimension;
  cells: (number | null)[][];
};

function matrix(data: HeatmapData, config: HeatmapProps["config"]): Matrix | string {
  const [x, y] = data.dimensions;
  if (x.field !== config.x || y.field !== config.y || x.field === y.field) {
    return "The query must return the configured horizontal and vertical dimensions in that order.";
  }
  const xs = new Map(x.values.map((value, index) => [value, index]));
  const ys = new Map(y.values.map((value, index) => [value, index]));
  if (xs.size !== x.values.length || ys.size !== y.values.length) return "Duplicate dimension values.";
  const cells = y.values.map(() => x.values.map((): number | null => null));
  const seen = new Set<string>();
  for (const { keys, value } of data.rows) {
    const i = xs.get(keys[0]);
    const j = ys.get(keys[1]);
    const row = j === undefined ? undefined : cells[j];
    if (i === undefined || !row || seen.has(JSON.stringify(keys))) return "Invalid or duplicate breakdown cell.";
    seen.add(JSON.stringify(keys));
    if (value !== null && (!Number.isFinite(value) || (config.scale === "log" && value <= 0))) {
      return config.scale === "log" ? "Logarithmic scale requires positive finite values. Choose linear scale for zero or negative values." : "The query returned a non-finite value.";
    }
    row[i] = value;
  }
  return { x, y, cells };
}

function Plot(props: { matrix: Matrix; title: string; config: HeatmapProps["config"] }) {
  const values = createMemo(() => props.matrix.cells.flatMap((row, y) => row.flatMap((value, x) =>
    value === null ? [] : [{ x, y, value }])));
  const missing = () => props.matrix.x.values.length * props.matrix.y.values.length - values().length;
  const format = (n: number) => formatNumber(n, props.config.format);
  const range = createMemo(() => values().reduce<[number, number]>(([low, high], { value }) => [Math.min(low, value), Math.max(high, value)], [Infinity, -Infinity]));
  const option = (): EChartsOption => {
    const transform = props.config.scale === "log" ? Math.log10 : (n: number) => n;
    const points = values().map(({ x, y, value }) => [x, y, transform(value), value]);
    const [low, high] = range();
    const min = transform(low);
    const max = transform(high);
    return {
      grid: { left: 90, right: 20, top: 20, bottom: 52 },
      xAxis: { type: "category", data: [...props.matrix.x.values], name: props.matrix.x.label, nameLocation: "middle", nameGap: 30, axisLabel: { interval: 0 }, splitArea: { show: false }, splitLine: { show: true } },
      yAxis: { type: "category", data: [...props.matrix.y.values], name: props.matrix.y.label, nameLocation: "middle", nameGap: 58, inverse: true, splitLine: { show: true } },
      visualMap: {
        type: "continuous", dimension: 2, min, max, show: false,
        inRange: { color: ["#dbeafe", "#60a5fa", "#1e40af"] },
      },
      tooltip: { trigger: "item", formatter: (param) => {
        if (Array.isArray(param) || !Array.isArray(param.value)) return "";
        const [x, y, , value] = param.value;
        return typeof x === "number" && typeof y === "number" && typeof value === "number"
          ? `${props.matrix.x.values[x]} · ${props.matrix.y.values[y]}\n${format(value)}` : "";
      } },
      series: [{ type: "heatmap", data: points, itemStyle: { borderColor: "#64748b", borderWidth: 1 } }],
    };
  };
  return (
    <Switch>
      <Match when={values().length === 0}>
        <p class={styles.message} role="status">No measured cells for the selected dimensions.</p>
      </Match>
      <Match when={values().length > 0}>
        <div class={styles.plot}>
          <Chart label={props.title + " heatmap"} description={`${props.matrix.x.label} by ${props.matrix.y.label}; ${values().length} measured cells, ${missing()} missing. ${props.config.scale} color scale.`} option={option()} />
        </div>
        <div class={styles.legend} aria-label="Color scale range">
          <span>{format(range()[0])}</span><span class={styles.ramp} aria-hidden="true" /><span>{format(range()[1])}</span>
        </div>
        <p class={styles.caption}>{props.config.scale === "log" ? "Logarithmic" : "Linear"} color scale · {missing()} missing {missing() === 1 ? "cell" : "cells"} (blank)</p>
        <details class={styles.values}>
          <summary>View cell values</summary>
          <div class={styles.scroll}>
            <table>
              <caption>{props.title} — {props.matrix.y.label} by {props.matrix.x.label}</caption>
              <thead><tr><th scope="col">{props.matrix.y.label}</th><For each={props.matrix.x.values}>{(value) => <th scope="col">{value}</th>}</For></tr></thead>
              <tbody><For each={props.matrix.cells}>{(row, index) => <tr>
                <th scope="row">{props.matrix.y.values[index()]}</th>
                <For each={row}>{(value) => <td>{value === null ? "No data" : format(value)}</td>}</For>
              </tr>}</For></tbody>
            </table>
          </div>
        </details>
      </Match>
    </Switch>
  );
}

function DataView(props: { data: HeatmapData; title: string; config: HeatmapProps["config"] }) {
  const result = createMemo(() => matrix(props.data, props.config));
  const error = () => { const m = result(); return typeof m === "string" ? m : undefined; };
  const valid = () => { const m = result(); return typeof m === "string" ? undefined : m; };
  return <Switch>
    <Match when={error()}>{(message) => <p class={styles.error} role="alert">{message()}</p>}</Match>
    <Match when={valid()}>{(m) => <Plot matrix={m()} title={props.title} config={props.config} />}</Match>
  </Switch>;
}

export function Heatmap(props: HeatmapProps) {
  return (
    <section class={styles.card} aria-label={props.title} aria-busy={props.state.kind === "loading" ? "true" : "false"}>
      <h2>{props.title}</h2>
      <Switch>
        <Match when={props.state.kind === "loading"}><p class={styles.message} role="status">Loading breakdown…</p></Match>
        <Match when={props.state.kind === "empty" && props.state}>{(state) => <p class={styles.message} role="status">No results for {state().filter}.</p>}</Match>
        <Match when={props.state.kind === "error" && props.state}>{(state) => <p class={styles.error} role="alert">{state().message}</p>}</Match>
        <Match when={props.state.kind === "partial" && props.state}>{(state) => <>
          <p class={styles.notice} role="status">Partial data: {state().reason}</p>
          <DataView data={state().data} title={props.title} config={props.config} />
        </>}</Match>
        <Match when={props.state.kind === "stale" && props.state}>{(state) => <>
          <p class={styles.notice} role="status">Stale data · last fetched {state().fetchedAt}</p>
          <DataView data={state().data} title={props.title} config={props.config} />
        </>}</Match>
        <Match when={props.state.kind === "ready" && props.state}>{(state) => <DataView data={state().data} title={props.title} config={props.config} />}</Match>
      </Switch>
    </section>
  );
}
