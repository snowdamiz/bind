import { createMemo, For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { Chart, ChartDrillLinks } from "../../charts/chart";
import {
  buildTimeSeriesPlot,
  describeTimeSeries,
  formatUtcTimestamp,
  hasPlottablePoints,
  resolveAnnotations,
  type ResolvedAnnotation,
  type TimeSeriesAnnotationKind,
  type TimeSeriesConfig,
  type TimeSeriesData,
  type TimeSeriesState,
} from "./option";
import styles from "./timeseries.module.css";

export type TimeSeriesSlots = {
  /** Secondary header content, such as timeframe metadata or item actions. */
  readonly header?: JSX.Element;
  /** Subtitle content rendered below the primitive heading. */
  readonly subtitle?: JSX.Element;
  /** Optional status notice rendered above the chart plot. */
  readonly notice?: JSX.Element;
  /** Footer content rendered below the plot and annotations bar. */
  readonly footer?: JSX.Element;
};

export type TimeSeriesProps = {
  readonly title: string;
  readonly description?: string;
  readonly config: TimeSeriesConfig;
  readonly state: TimeSeriesState;
  readonly slots?: TimeSeriesSlots;
};

const ANNOTATION_LABELS: Record<TimeSeriesAnnotationKind, string> = {
  deploys: "Deploy",
  alerts: "Alert",
  parser_changes: "Parser change",
};

export function TimeSeriesFrame(props: {
  readonly title: string;
  readonly busy: boolean;
  readonly subtitle?: JSX.Element | undefined;
  readonly header?: JSX.Element | undefined;
  readonly notice?: JSX.Element | undefined;
  readonly footer?: JSX.Element | undefined;
  readonly children: JSX.Element;
}) {
  return (
    <section
      class={styles.card}
      aria-label={props.title}
      aria-busy={props.busy ? "true" : "false"}
    >
      <header class={styles.header}>
        <div class={styles.heading}>
          <h2 class={styles.title}>{props.title}</h2>
          <Show when={props.subtitle}>
            <div class={styles.subtitle}>{props.subtitle}</div>
          </Show>
        </div>
        <Show when={props.header}>
          <div class={styles.headerSlot}>{props.header}</div>
        </Show>
      </header>
      <Show when={props.notice}>{props.notice}</Show>
      {props.children}
      <Show when={props.footer}>
        <footer class={styles.footer}>{props.footer}</footer>
      </Show>
    </section>
  );
}

export function TimeSeriesNotice(props: {
  readonly kind: "partial" | "stale";
  readonly detail: string;
}) {
  return (
    <p class={styles.notice} data-state={props.kind} role="status">
      {props.kind === "partial"
        ? `Partial data · ${props.detail}`
        : `Stale data · Last fetched ${props.detail}`}
    </p>
  );
}

export function TimeSeriesAnnotationsBar(props: {
  readonly annotations: readonly ResolvedAnnotation[];
}) {
  return (
    <Show when={props.annotations.length > 0}>
      <ul class={styles.annotations} aria-label="Annotations">
        <For each={props.annotations}>
          {(annotation) => (
            <li class={styles.annotation} data-kind={annotation.kind}>
              <span class={styles.annotationKind}>{ANNOTATION_LABELS[annotation.kind]}</span>
              <Show when={annotation.href} fallback={<span>{annotation.label}</span>}>
                {(href) => <a href={href()}>{annotation.label}</a>}
              </Show>
              <time class={styles.annotationTime} datetime={annotation.iso}>
                {formatUtcTimestamp(annotation.timestampMs)}
              </time>
            </li>
          )}
        </For>
      </ul>
    </Show>
  );
}

export function TimeSeriesPlot(props: {
  readonly title: string;
  readonly config: TimeSeriesConfig;
  readonly data: TimeSeriesData;
}) {
  const plottable = createMemo(() => hasPlottablePoints(props.data));
  const plot = createMemo(() => buildTimeSeriesPlot(props.data, props.config));
  const description = createMemo(() => describeTimeSeries(props.data, props.config));
  const annotations = createMemo(() => resolveAnnotations(props.data, props.config.annotations));

  return (
    <Show
      when={plottable()}
      fallback={
        <div class={styles.placeholder} role="status">
          <strong>No plottable points</strong>
          <span>Every time bucket in the selected range is empty.</span>
        </div>
      }
    >
      <div class={styles.plot}>
        <Chart
          label={props.title}
          description={description()}
          option={plot().option}
          format={props.config.y_format ?? "number"}
          drillDown={plot().targets}
        />
      </div>
      <ChartDrillLinks targets={plot().targets} />
      <TimeSeriesAnnotationsBar annotations={annotations()} />
    </Show>
  );
}

export function TimeSeries(props: TimeSeriesProps) {
  const stateNotice = () => {
    const state = props.state;
    if (state.kind === "partial") {
      return <TimeSeriesNotice kind="partial" detail={state.reason} />;
    }
    if (state.kind === "stale") {
      return <TimeSeriesNotice kind="stale" detail={state.lastFetched} />;
    }
    return undefined;
  };

  const composedNotice = () => {
    const builtIn = stateNotice();
    const custom = props.slots?.notice;
    if (builtIn && custom) {
      return (
        <>
          {builtIn}
          {custom}
        </>
      );
    }
    return builtIn ?? custom;
  };

  const subtitle = () =>
    props.slots?.subtitle ?? (props.description ? <p>{props.description}</p> : undefined);

  const body = () => {
    const state = props.state;
    switch (state.kind) {
      case "loading":
        return (
          <div class={styles.placeholder} role="status">
            Loading time series…
          </div>
        );
      case "empty":
        return (
          <div class={styles.placeholder} role="status">
            <strong>No matching data</strong>
            <span>{state.filter}</span>
          </div>
        );
      case "error":
        return (
          <div class={styles.placeholder} role="alert">
            <strong>Could not load time series</strong>
            <span>{state.message}</span>
          </div>
        );
      case "partial":
      case "stale":
      case "ready":
        return <TimeSeriesPlot title={props.title} config={props.config} data={state.data} />;
      default: {
        const exhaustive: never = state;
        return exhaustive;
      }
    }
  };

  return (
    <TimeSeriesFrame
      title={props.title}
      busy={props.state.kind === "loading"}
      subtitle={subtitle()}
      header={props.slots?.header}
      notice={composedNotice()}
      footer={props.slots?.footer}
    >
      {body()}
    </TimeSeriesFrame>
  );
}
