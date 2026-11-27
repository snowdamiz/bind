import { render } from "@solidjs/web";
import { createMemo, createSignal } from "solid-js";
import type { EChartsOption } from "echarts";
import { Chart } from "../../../src/dashboard/charts/chart.tsx";
import {
  ANNOTATION_SOURCES,
  ANNOTATION_SOURCE_LABELS,
  AnnotationOverlayBar,
  InspectDrawer,
  InspectableItemFrame,
  adaptTimeSeriesData,
  buildAnnotationChartMarks,
  createEntityListHrefResolver,
  createTableRowDrillDown,
  registerAnnotationChartComponents,
  type AnnotationSource,
  type InspectItem,
  type NormalizedAnnotation,
  type ResolvedDrillDown,
} from "../../../src/dashboard/inspect/index.ts";
import { AlertList } from "../../../src/dashboard/primitives/alert_list/alert-list.tsx";
import { Bar } from "../../../src/dashboard/primitives/bar/bar.tsx";
import { Distribution } from "../../../src/dashboard/primitives/distribution/index.tsx";
import { EntityList } from "../../../src/dashboard/primitives/entity_list/entity-list.tsx";
import { EntityTimeline } from "../../../src/dashboard/primitives/entity_timeline/index.tsx";
import { Funnel } from "../../../src/dashboard/primitives/funnel/funnel.tsx";
import { Heatmap } from "../../../src/dashboard/primitives/heatmap/heatmap.tsx";
import { LogStream } from "../../../src/dashboard/primitives/log_stream/log-stream.tsx";
import { MetricTile } from "../../../src/dashboard/primitives/metric_tile/metric_tile.tsx";
import { Note } from "../../../src/dashboard/primitives/note/note.tsx";
import { Retention } from "../../../src/dashboard/primitives/retention/retention.tsx";
import { Table } from "../../../src/dashboard/primitives/table/table.tsx";
import {
  DENSE_ANNOTATIONS,
  FIXTURE_NOW,
  FIXTURE_NOW_MS,
  FIXTURE_PROJECT,
  INSPECT_ITEMS,
  LOG_STREAM_LINES,
  STANDARD_ANNOTATIONS,
  TIMESERIES_DATA,
} from "./fixtures.ts";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

registerAnnotationChartComponents();

type ServiceRow = { service: string; requests: number; errors: number };

const SERVICE_ROWS: readonly ServiceRow[] = [
  { service: "checkout", requests: 1420, errors: 18 },
  { service: "search", requests: 1310, errors: 16 },
  { service: "account", requests: 1200, errors: 14 },
  { service: "billing", requests: 1090, errors: 12 },
];

function itemByPrimitive(primitive: InspectItem["primitive"]): InspectItem {
  const found = INSPECT_ITEMS.find((entry) => entry.primitive === primitive);
  if (!found) throw new Error(`Missing fixture item for ${primitive}`);
  return found;
}

function InspectStory() {
  const [selectedId, setSelectedId] = createSignal<string | null>(null);
  const [pinnedIds, setPinnedIds] = createSignal<ReadonlySet<string>>(
    new Set(INSPECT_ITEMS.filter((item) => item.ownership.pinned).map((item) => item.id)),
  );
  const [enabledSources, setEnabledSources] = createSignal<readonly AnnotationSource[]>(ANNOTATION_SOURCES);
  const [denseAnnotations, setDenseAnnotations] = createSignal(false);
  const [lastDrillDown, setLastDrillDown] = createSignal<ResolvedDrillDown | null>(null);
  const [lastAnnotationClick, setLastAnnotationClick] = createSignal<string>("None");
  const [lastAction, setLastAction] = createSignal<string>("None");

  const adaptedSeries = createMemo(() =>
    adaptTimeSeriesData(
      TIMESERIES_DATA,
      denseAnnotations() ? DENSE_ANNOTATIONS : STANDARD_ANNOTATIONS,
      {
        enabledSources: enabledSources(),
        itemEventTypes: ["evt_01JD8Q2KZZ"],
      },
    ),
  );

  const itemsWithLiveState = createMemo<readonly InspectItem[]>(() =>
    INSPECT_ITEMS.map((item) => {
      const pinned = pinnedIds().has(item.id);
      const annotations =
        item.primitive === "timeseries" ? adaptedSeries().prepared : item.annotations;
      return {
        ...item,
        ownership: { ...item.ownership, pinned },
        annotations,
      };
    }),
  );

  const itemFor = (primitive: InspectItem["primitive"]): InspectItem =>
    itemsWithLiveState().find((entry) => entry.primitive === primitive) ?? itemByPrimitive(primitive);

  const selectedItem = createMemo<InspectItem | null>(() => {
    const id = selectedId();
    if (!id) return null;
    return itemsWithLiveState().find((entry) => entry.id === id) ?? null;
  });

  const timeseriesOption = createMemo<EChartsOption>(() => {
    const adapted = adaptedSeries();
    const seriesPoints = adapted.data.series[0]?.points ?? [];
    const domainMaxMs = Date.parse("2026-11-26T14:00:00Z");
    const marks = buildAnnotationChartMarks(adapted.prepared, domainMaxMs);

    return {
      useUTC: true,
      grid: { left: 80, right: 20, top: 32, bottom: 32 },
      xAxis: { type: "time", boundaryGap: [0, 0] },
      yAxis: { type: "value" },
      tooltip: { trigger: "axis" },
      series: [
        {
          id: "revenue",
          name: "Revenue (USD)",
          type: "line",
          smooth: false,
          areaStyle: { opacity: 0.2 },
          lineStyle: { width: 2 },
          data: seriesPoints.map((point) => [
            typeof point.timestamp === "number" ? point.timestamp : Date.parse(point.timestamp),
            point.value,
          ]),
          ...(marks.markLine ? { markLine: marks.markLine } : {}),
          ...(marks.markArea ? { markArea: marks.markArea } : {}),
        },
      ],
    };
  });

  const toggleSource = (source: AnnotationSource) => {
    setEnabledSources((prev) =>
      prev.includes(source) ? prev.filter((item) => item !== source) : [...prev, source],
    );
  };

  const handleDrillDown = (resolved: ResolvedDrillDown) => {
    setLastDrillDown(resolved);
  };

  const handleAnnotationLink = (annotation: NormalizedAnnotation, href: string) => {
    setLastAnnotationClick(`${annotation.kind}:${annotation.id} -> ${href}`);
  };

  const tableRowLink = createTableRowDrillDown<ServiceRow>({
    link: { to: "logs", filters_from: ["time", "scope", "group"] },
    label: (row) => `Open ${row.service} logs`,
    contextForRow: (row) => ({
      project: FIXTURE_PROJECT,
      time: { kind: "relative", range: "24h" },
      scope: { env: "production" },
      group: { field: "service", value: row.service },
      nowMs: FIXTURE_NOW_MS,
    }),
    onNavigate: (resolved) => handleDrillDown(resolved),
  });

  const entityHref = createEntityListHrefResolver({
    link: { to: "entity_timeline", entity: "account", filters_from: ["time", "scope"] },
    baseContext: {
      project: FIXTURE_PROJECT,
      time: { kind: "relative", range: "7d" },
      scope: { env: "production" },
      nowMs: FIXTURE_NOW_MS,
    },
    isAuthorized: (_kind, id) => id !== "acct_restricted",
  });

  return (
    <>
      <header class="intro">
        <h1>Inspect drawer, drill-downs, and annotations</h1>
        <p>
          Fixture showcase covering all thirteen display primitives with Query IR, visible compiled
          SQL, ten sample rows, provenance, freshness, typed drill-down destinations, and
          timeseries annotation overlays.
        </p>
      </header>

      <section class="readout" aria-label="Interaction readout">
        <div class="readout-item">
          <span class="readout-label">Last drill-down kind</span>
          <span class="readout-value" data-testid="drilldown-kind">
            {lastDrillDown()?.kind ?? "None"}
          </span>
        </div>
        <div class="readout-item">
          <span class="readout-label">Last drill-down href</span>
          <span class="readout-value" data-testid="drilldown-href">
            {lastDrillDown()?.href ?? "None"}
          </span>
        </div>
        <div class="readout-item">
          <span class="readout-label">Last annotation link</span>
          <span class="readout-value" data-testid="annotation-link-clicked">
            {lastAnnotationClick()}
          </span>
        </div>
        <div class="readout-item">
          <span class="readout-label">Last drawer action</span>
          <span class="readout-value" data-testid="drawer-action">
            {lastAction()}
          </span>
        </div>
      </section>

      <section class="controls" aria-label="Annotation overlay controls">
        {ANNOTATION_SOURCES.map((source) => (
          <label>
            <input
              type="checkbox"
              checked={enabledSources().includes(source)}
              onChange={() => toggleSource(source)}
            />
            {ANNOTATION_SOURCE_LABELS[source]}
          </label>
        ))}
        <label>
          <input
            type="checkbox"
            checked={denseAnnotations()}
            onChange={(event) => setDenseAnnotations(event.currentTarget.checked)}
          />
          Dense annotations (&gt;50 cap)
        </label>
      </section>

      <div class="grid">
        <div class="grid-wide">
          <InspectableItemFrame
            item={itemFor("timeseries")}
            onInspect={(item) => setSelectedId(item.id)}
            onDrillDown={(resolved) => handleDrillDown(resolved)}
          >
            <section class="timeseries-card" aria-label="Revenue per hour">
              <h2>Revenue per hour</h2>
              <div class="timeseries-plot">
                <Chart
                  label="Revenue per hour"
                  description={`Hourly revenue series with ${adaptedSeries().data.annotations.length} overlaid annotations.`}
                  option={timeseriesOption()}
                  format="currency_usd"
                />
              </div>
              <AnnotationOverlayBar
                prepared={adaptedSeries().prepared}
                label="Timeseries annotations"
                onSelectLink={handleAnnotationLink}
              />
            </section>
          </InspectableItemFrame>
        </div>

        <InspectableItemFrame
          item={itemFor("metric_tile")}
          onInspect={(item) => setSelectedId(item.id)}
          onDrillDown={(resolved) => handleDrillDown(resolved)}
        >
          <MetricTile
            title="Daily revenue"
            config={{ format: "currency_usd", compare: "previous_period", good_direction: "up" }}
            state={{
              kind: "ready",
              result: {
                kind: "series",
                value: 29860,
                previous: { kind: "available", value: 26120 },
                points: [
                  { label: "09:00", value: 4120 },
                  { label: "10:00", value: 4680 },
                  { label: "12:00", value: 5140 },
                  { label: "14:00", value: 6240 },
                ],
              },
            }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("bar")}
          onInspect={(item) => setSelectedId(item.id)}
          onDrillDown={(resolved) => handleDrillDown(resolved)}
        >
          <Bar
            title="Requests by service"
            orientation="horizontal"
            format="number"
            state={{
              kind: "ready",
              data: {
                items: [
                  { label: "checkout", value: 1420 },
                  { label: "search", value: 1310 },
                  { label: "account", value: 1200 },
                ],
                other: { value: 490 },
              },
            }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("funnel")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <Funnel
            title="Checkout conversion"
            window="1 hour"
            state={{
              kind: "ready",
              data: {
                kind: "total",
                steps: [
                  { label: "Cart viewed", count: 4820 },
                  { label: "Checkout started", count: 2410 },
                  { label: "Order paid", count: 1240 },
                ],
              },
            }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("retention")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <Retention
            title="Weekly actor retention"
            config={{ period: "week", periods_shown: 4 }}
            state={{
              kind: "ready",
              cohorts: [
                { label: "Nov 2", values: [1, 0.64, 0.48, 0.39] },
                { label: "Nov 9", values: [1, 0.68, 0.51, null] },
                { label: "Nov 16", values: [1, 0.72, null, null] },
              ],
            }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("distribution")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <Distribution
            title="Checkout latency distribution"
            field="duration_ms"
            format="duration_ms"
            state={{
              kind: "ready",
              data: {
                buckets: [
                  { lower: 0, upper: 100, count: 480 },
                  { lower: 100, upper: 200, count: 620 },
                  { lower: 200, upper: 400, count: 260 },
                  { lower: 400, upper: 800, count: 90 },
                ],
                quantiles: [
                  { percentile: 50, value: 145 },
                  { percentile: 95, value: 420 },
                  { percentile: 99, value: 690 },
                ],
              },
            }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("heatmap")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <Heatmap
            title="Traffic by hour and weekday"
            config={{ x: "hour", y: "weekday", scale: "linear", format: "number" }}
            state={{
              kind: "ready",
              data: {
                dimensions: [
                  { field: "hour", label: "Hour", values: ["00:00", "06:00", "12:00", "18:00"] },
                  { field: "weekday", label: "Weekday", values: ["Mon", "Tue", "Wed"] },
                ],
                rows: [
                  { keys: ["00:00", "Mon"], value: 18 },
                  { keys: ["06:00", "Mon"], value: 42 },
                  { keys: ["12:00", "Mon"], value: 120 },
                  { keys: ["18:00", "Mon"], value: 95 },
                  { keys: ["00:00", "Tue"], value: 22 },
                  { keys: ["06:00", "Tue"], value: 50 },
                  { keys: ["12:00", "Tue"], value: 145 },
                  { keys: ["18:00", "Tue"], value: 110 },
                  { keys: ["00:00", "Wed"], value: 15 },
                  { keys: ["06:00", "Wed"], value: 39 },
                  { keys: ["12:00", "Wed"], value: 132 },
                  { keys: ["18:00", "Wed"], value: 102 },
                ],
              },
            }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("table")}
          onInspect={(item) => setSelectedId(item.id)}
          onDrillDown={(resolved) => handleDrillDown(resolved)}
        >
          <Table
            label="Service breakdown table"
            columns={[
              { id: "service", label: "Service", kind: "text", value: (row) => row.service },
              { id: "requests", label: "Requests", kind: "number", value: (row) => row.requests },
              { id: "errors", label: "Errors", kind: "number", value: (row) => row.errors },
            ]}
            state={{ kind: "ready", rows: SERVICE_ROWS }}
            rowLink={tableRowLink}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("log_stream")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <LogStream
            title="Recent checkout logs"
            config={{ columns: ["timestamp", "severity", "service", "body"], live: true, wrap: true }}
            state={{ kind: "ready", rows: LOG_STREAM_LINES.slice(0, 4), next: null }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("entity_list")}
          onInspect={(item) => setSelectedId(item.id)}
          onDrillDown={(resolved) => handleDrillDown(resolved)}
        >
          <div
            onClick={(event) => {
              const target = event.target;
              if (target instanceof HTMLAnchorElement) {
                const href = target.getAttribute("href");
                if (href?.includes("/events/entities/")) {
                  event.preventDefault();
                  handleDrillDown({
                    kind: "entity_timeline",
                    href,
                    label: `Open account timeline for ${target.textContent ?? ""}`,
                    entityKind: "account",
                    entityId: target.textContent ?? "",
                    filters: [{ field: "env", op: "eq", value: "production" }],
                    appliedSources: ["entity", "time", "scope"],
                  });
                }
              }
            }}
          >
            <EntityList
              title="Top accounts by revenue"
              config={{
                entity: "account",
                columns: [
                  { measure: "revenue", label: "Revenue", format: "currency_usd" },
                  { measure: "orders", label: "Orders", format: "number" },
                ],
                row_link: "entity_timeline",
              }}
              state={{
                kind: "ready",
                rows: [
                  { id: "acct_acme", rank: 1, measures: { revenue: 5800, orders: 48 } },
                  { id: "acct_globex", rank: 2, measures: { revenue: 5380, orders: 45 } },
                  { id: "acct_restricted", rank: 3, measures: { revenue: 4960, orders: 42 } },
                ],
              }}
              authorizedEntityHref={entityHref}
            />
          </div>
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("entity_timeline")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <EntityTimeline
            title="Account activity timeline"
            config={{
              entity: { kind: "account", id: "acct_acme" },
              event_types: [
                { id: "evt_cart_view", name: "cart.viewed" },
                { id: "evt_01JD8Q2KZZ", name: "order.paid" },
              ],
            }}
            state={{
              kind: "ready",
              events: [
                {
                  id: "ev_1",
                  eventType: "evt_cart_view",
                  timestamp: "2026-11-26T13:10:00Z",
                  summary: "Viewed checkout cart with 3 items",
                },
                {
                  id: "ev_2",
                  eventType: "evt_01JD8Q2KZZ",
                  timestamp: "2026-11-26T13:15:00Z",
                  summary: "Completed payment for $240.00",
                },
              ],
            }}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("alert_list")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <AlertList
            title="Active checkout incidents"
            config={{
              rules: ["alr_01JDB2K8P0", "alr_01JDB2K8P1"],
              states: ["firing", "acknowledged", "resolved"],
            }}
            state={{
              kind: "ready",
              incidents: [
                {
                  id: "inc_01JDB9001",
                  ruleId: "alr_01JDB2K8P0",
                  ruleName: "Checkout error rate > 2%",
                  state: "firing",
                  openedAt: FIXTURE_NOW_MS - 35 * 60_000,
                },
                {
                  id: "inc_01JDB9002",
                  ruleId: "alr_01JDB2K8P1",
                  ruleName: "Ingestion lag elevated",
                  state: "acknowledged",
                  openedAt: FIXTURE_NOW_MS - 90 * 60_000,
                },
              ],
            }}
            project={{ org: "acme", slug: "storefront" }}
            now={FIXTURE_NOW_MS}
          />
        </InspectableItemFrame>

        <InspectableItemFrame
          item={itemFor("note")}
          onInspect={(item) => setSelectedId(item.id)}
        >
          <Note
            config={{
              text: "Production checkout recorded {{revenue}} across {{orders}} paid orders. See [checkout logs](/acme/storefront/logs).",
              bindings: [{ name: "revenue" }, { name: "orders" }],
            }}
            state={{ kind: "ready", values: { revenue: 29860, orders: 1240 } }}
          />
        </InspectableItemFrame>
      </div>

      <InspectDrawer
        item={selectedItem()}
        open={selectedItem() !== null}
        now={FIXTURE_NOW}
        onClose={() => setSelectedId(null)}
        onDrillDown={(resolved) => handleDrillDown(resolved)}
        onSelectAnnotationLink={handleAnnotationLink}
        onAskAbout={(item) => setLastAction(`ask:${item.id}`)}
        onPinToggle={(item) => {
          setPinnedIds((prev) => {
            const next = new Set(prev);
            if (next.has(item.id)) next.delete(item.id);
            else next.add(item.id);
            return next;
          });
          setLastAction(`pin:${item.id}`);
        }}
      />
    </>
  );
}

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing inspect story root");
render(() => <InspectStory />, root);
