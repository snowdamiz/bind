import { createEffect, createMemo, createSignal, For, onSettled, Show } from "solid-js";
import { init, use, type EChartsType } from "echarts/core";
import { BarChart, LineChart, FunnelChart, HeatmapChart } from "echarts/charts";
import { GridComponent, LegendComponent, TooltipComponent, VisualMapComponent, DatasetComponent, MarkLineComponent } from "echarts/components";
import { SVGRenderer } from "echarts/renderers";
import type { ECElementEvent, EChartsOption } from "echarts";
import { formatNumber, type NumberFormat } from "./format";
import styles from "./chart.module.css";

use([LineChart, BarChart, FunnelChart, HeatmapChart, GridComponent, LegendComponent,
  TooltipComponent, VisualMapComponent, DatasetComponent, MarkLineComponent, SVGRenderer]);

export type ChartProps = {
  option: EChartsOption;
  label: string;
  description: string;
  format?: NumberFormat;
  drillDown?: ChartDrillTargets | undefined;
};

export type ChartDrillLink = { href: string; label: string };
/** Indexed by the ECharts series and datum indexes, including gaps. */
export type ChartDrillTargets = readonly (readonly (ChartDrillLink | undefined)[])[];

export function ChartDrillLinks(props: { targets: ChartDrillTargets | undefined }) {
  const links = createMemo(() => props.targets?.flat().filter((link) => link !== undefined) ?? []);
  const [expanded, setExpanded] = createSignal(false);
  return (
    <Show when={links().length > 0}>
      <details class={styles.drillDown} onToggle={(event) => setExpanded(event.currentTarget.open)}>
        <summary>Drill down</summary>
        <Show when={expanded()}>
          <ul>
            <For each={links()}>{(link) => <li><a href={link.href}>{link.label}</a></li>}</For>
          </ul>
        </Show>
      </details>
    </Show>
  );
}

const lightPalette = ["#0072b2", "#b34f00", "#007b56", "#9a3975", "#735800", "#4a519e"];
const darkPalette = ["#56b4e9", "#e69f00", "#4ecb9b", "#e49ac7", "#f0e442", "#afb7ff"];

function tokenColor(host: HTMLElement, token: string): string {
  const probe = document.createElement("span");
  probe.style.color = `var(${token})`;
  host.append(probe);
  const color = getComputedStyle(probe).color;
  probe.remove();
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 1;
  const ctx = canvas.getContext("2d");
  if (!ctx) return color;
  ctx.fillStyle = color;
  ctx.fillRect(0, 0, 1, 1);
  const [r, g, b] = ctx.getImageData(0, 0, 1, 1).data;
  return `rgb(${r}, ${g}, ${b})`;
}

function theme(host: HTMLElement, dark: boolean) {
  const text = tokenColor(host, "--color-text");
  const muted = tokenColor(host, "--color-text-muted");
  const border = tokenColor(host, "--color-border");
  const surface = tokenColor(host, "--color-surface");
  const axis = {
    axisLabel: { color: muted },
    axisLine: { lineStyle: { color: border } },
    splitLine: { lineStyle: { color: border } },
  };
  return {
    darkMode: dark,
    color: dark ? darkPalette : lightPalette,
    backgroundColor: "transparent",
    textStyle: { color: text, fontFamily: getComputedStyle(host).fontFamily },
    categoryAxis: axis,
    valueAxis: axis,
    timeAxis: axis,
    logAxis: axis,
    legend: { textStyle: { color: text } },
    tooltip: { backgroundColor: surface, borderColor: border, textStyle: { color: text } },
  };
}

export function Chart(props: ChartProps) {
  let host!: HTMLDivElement;
  const [instance, setInstance] = createSignal<EChartsType>();
  const [dark, setDark] = createSignal(false);

  onSettled(() => {
    const media = matchMedia("(prefers-color-scheme: dark)");
    const update = () => setDark(media.matches);
    update();
    const chart = init(host, theme(host, media.matches), { renderer: "svg" });
    const onSeriesClick = ({ seriesIndex, dataIndex }: ECElementEvent) => {
      if (seriesIndex === undefined || dataIndex === undefined) return;
      const link = props.drillDown?.[seriesIndex]?.[dataIndex];
      if (link) window.location.assign(link.href);
    };
    chart.on("click", "series", onSeriesClick);
    setInstance(chart);
    const observer = new ResizeObserver(() => {
      if (host.clientWidth && host.clientHeight) chart.resize();
    });
    observer.observe(host);
    media.addEventListener("change", update);
    return () => {
      media.removeEventListener("change", update);
      observer.disconnect();
      chart.off("click", onSeriesClick);
      chart.dispose();
    };
  });

  createEffect(
    () => ({ chart: instance(), dark: dark(), option: props.option, format: props.format }),
    ({ chart, dark, option, format }) => {
      if (!chart) return;
      const formatValue = (value: unknown) => typeof value === "number" ? formatNumber(value, format) : String(value ?? "—");
      const axes = <T extends Exclude<NonNullable<EChartsOption["xAxis"] | EChartsOption["yAxis"]>, unknown[]>>(axis: T | T[]): T[] =>
        (Array.isArray(axis) ? axis : [axis]).map((entry) =>
          entry.type === "category" || entry.type === "time" || ("data" in entry && entry.data !== undefined) ? entry : {
            ...entry, axisLabel: { ...entry.axisLabel, formatter: formatValue },
          });
      chart.setTheme(theme(host, dark));
      chart.setOption({
        ...option,
        color: dark ? darkPalette : lightPalette,
        animation: false,
        ...(option.yAxis ? { yAxis: axes(option.yAxis) } : {}),
        ...(option.xAxis ? { xAxis: axes(option.xAxis) } : {}),
        tooltip: (Array.isArray(option.tooltip) ? option.tooltip : [option.tooltip ?? {}]).map((tooltip) => ({
          ...tooltip, renderMode: "richText", valueFormatter: formatValue,
        })),
      }, { notMerge: true });
    },
  );

  return (
    <div class={styles.frame} role="img" aria-label={props.label} aria-description={props.description}>
      <div class={styles.chart} ref={host} aria-hidden="true" />
    </div>
  );
}
