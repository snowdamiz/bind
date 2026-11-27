import { For } from "solid-js";
import { render } from "@solidjs/web";
import {
  TimeSeries,
  type TimeSeriesConfig,
  type TimeSeriesData,
  type TimeSeriesSlots,
  type TimeSeriesState,
} from "../../../src/dashboard/primitives/timeseries";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const DAY_START = Date.UTC(2026, 10, 26, 0, 0, 0);
const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const WEEK_START = Date.UTC(2026, 10, 20, 0, 0, 0);

const lineData: TimeSeriesData = {
  series: [
    {
      id: "p95",
      name: "p95 latency",
      points: [
        { timestamp: DAY_START, value: 320 },
        { timestamp: DAY_START + 2 * HOUR, value: 345 },
        { timestamp: DAY_START + 4 * HOUR, value: 390 },
        { timestamp: DAY_START + 6 * HOUR, value: 460 },
        { timestamp: DAY_START + 8 * HOUR, value: 355 },
        { timestamp: DAY_START + 10 * HOUR, value: 310 },
        { timestamp: DAY_START + 12 * HOUR, value: 295 },
      ],
    },
    {
      id: "p50",
      name: "p50 latency",
      points: [
        { timestamp: DAY_START, value: 135 },
        { timestamp: DAY_START + 2 * HOUR, value: 142 },
        { timestamp: DAY_START + 4 * HOUR, value: 158 },
        { timestamp: DAY_START + 6 * HOUR, value: 174 },
        { timestamp: DAY_START + 8 * HOUR, value: 146 },
        { timestamp: DAY_START + 10 * HOUR, value: 132 },
        { timestamp: DAY_START + 12 * HOUR, value: 128 },
      ],
    },
  ],
  annotations: [
    { id: "dep_1", kind: "deploys", timestamp: DAY_START + 6 * HOUR, label: "v2.14.0" },
  ],
};

const partialData: TimeSeriesData = {
  series: lineData.series.map((entry) => ({
    ...entry,
    points: entry.points.map((point, index) =>
      index === entry.points.length - 1 ? { ...point, value: null } : point,
    ),
  })),
  annotations: lineData.annotations ?? [],
};

const areaData: TimeSeriesData = {
  series: [
    {
      id: "revenue",
      name: "Gross revenue",
      points: [
        { timestamp: WEEK_START, value: 1240 },
        { timestamp: WEEK_START + DAY, value: 1490 },
        { timestamp: WEEK_START + 2 * DAY, value: 1380 },
        { timestamp: WEEK_START + 3 * DAY, value: 1860 },
        { timestamp: WEEK_START + 4 * DAY, value: 2140 },
        { timestamp: WEEK_START + 5 * DAY, value: 1980 },
        { timestamp: WEEK_START + 6 * DAY, value: 2380 },
      ],
    },
  ],
  annotations: [
    { id: "dep_rev", kind: "deploys", timestamp: WEEK_START + 3 * DAY, label: "Pricing v2" },
    { id: "alt_rev", kind: "alerts", timestamp: WEEK_START + 5 * DAY, label: "Webhook delay" },
  ],
};

const stackedBarData: TimeSeriesData = {
  series: [
    {
      id: "web",
      name: "Web",
      points: [
        { timestamp: DAY_START + 2 * HOUR, value: 210 },
        { timestamp: DAY_START + 4 * HOUR, value: 265 },
        { timestamp: DAY_START + 6 * HOUR, value: 340 },
        { timestamp: DAY_START + 8 * HOUR, value: 390 },
        { timestamp: DAY_START + 10 * HOUR, value: 315 },
        { timestamp: DAY_START + 12 * HOUR, value: 280 },
      ],
    },
    {
      id: "mobile",
      name: "Mobile",
      points: [
        { timestamp: DAY_START + 2 * HOUR, value: 140 },
        { timestamp: DAY_START + 4 * HOUR, value: 175 },
        { timestamp: DAY_START + 6 * HOUR, value: 220 },
        { timestamp: DAY_START + 8 * HOUR, value: 245 },
        { timestamp: DAY_START + 10 * HOUR, value: 195 },
        { timestamp: DAY_START + 12 * HOUR, value: 185 },
      ],
    },
    {
      id: "api",
      name: "API",
      points: [
        { timestamp: DAY_START + 2 * HOUR, value: 65 },
        { timestamp: DAY_START + 4 * HOUR, value: 80 },
        { timestamp: DAY_START + 6 * HOUR, value: 95 },
        { timestamp: DAY_START + 10 * HOUR, value: 90 },
        { timestamp: DAY_START + 12 * HOUR, value: 75 },
      ],
    },
  ],
};

type StoryCase = {
  readonly id: string;
  readonly title: string;
  readonly config: TimeSeriesConfig;
  readonly state: TimeSeriesState;
  readonly slots?: TimeSeriesSlots;
};

const cases: readonly StoryCase[] = [
  {
    id: "ready",
    title: "Request latency · ready",
    config: { style: "line", y_format: "duration_ms", annotations: ["deploys"] },
    state: { kind: "ready", data: lineData },
    slots: {
      subtitle: <p>Hourly p50 and p95 latency across checkout (UTC)</p>,
      header: <span class="slot-pill">Lines · 12h UTC</span>,
      footer: (
        <>
          <span>Interval: 2h</span>
          <span>2 series · UTC ticks</span>
        </>
      ),
    },
  },
  {
    id: "area",
    title: "Daily revenue · area",
    config: { style: "area", y_format: "currency_usd", annotations: ["deploys", "alerts"] },
    state: { kind: "ready", data: areaData },
    slots: {
      subtitle: <p>Settled order.paid volume in production</p>,
      header: <span class="slot-pill">Area · 7d UTC</span>,
      footer: (
        <>
          <span>Interval: 1d</span>
          <span>Annotations: deploys, alerts</span>
        </>
      ),
    },
  },
  {
    id: "stacked-bars",
    title: "Orders by channel · stacked-bars",
    config: { style: "bar", stack: true, y_format: "number" },
    state: { kind: "ready", data: stackedBarData },
    slots: {
      subtitle: <p>Completed orders grouped by client channel</p>,
      header: <span class="slot-pill">Stacked bars · 12h UTC</span>,
      footer: (
        <>
          <span>Interval: 2h</span>
          <span>3 stacked series</span>
        </>
      ),
    },
  },
  {
    id: "loading",
    title: "Request latency · loading",
    config: { style: "line", y_format: "duration_ms" },
    state: { kind: "loading" },
  },
  {
    id: "empty",
    title: "Request latency · empty",
    config: { style: "line", y_format: "duration_ms" },
    state: { kind: "empty", filter: "Environment = staging and service = checkout" },
  },
  {
    id: "error",
    title: "Request latency · error",
    config: { style: "line", y_format: "duration_ms" },
    state: { kind: "error", message: "The query timed out. Try a shorter time range." },
  },
  {
    id: "partial",
    title: "Request latency · partial",
    config: { style: "line", y_format: "duration_ms", annotations: ["deploys"] },
    state: {
      kind: "partial",
      data: partialData,
      reason: "One ingestion region has not reported the latest bucket.",
    },
  },
  {
    id: "stale",
    title: "Request latency · stale",
    config: { style: "line", y_format: "duration_ms", annotations: ["deploys"] },
    state: {
      kind: "stale",
      data: lineData,
      lastFetched: "26 Nov 2026, 11:45 UTC",
    },
  },
];

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing timeseries fixture root");
render(
  () => (
    <For each={cases}>
      {(story) => (
        <TimeSeries
          title={story.title}
          config={story.config}
          state={story.state}
          {...(story.slots ? { slots: story.slots } : {})}
        />
      )}
    </For>
  ),
  root,
);
