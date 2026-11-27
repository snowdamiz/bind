import { createEffect, createMemo, createSignal, type Accessor } from "solid-js";
import { fetchAnnotations } from "../../api/dashboard-annotations.ts";
import { toDate } from "../../logs/time.ts";
import { canonicalJson, querySourceEventIds } from "../controls/query-ir.ts";
import {
  ANNOTATION_SOURCES, buildAnnotationChartMarks, prepareAnnotations, registerAnnotationChartComponents,
  type PreparedAnnotations,
} from "../inspect/annotations.ts";
import type { ItemSpec } from "../builder/spec.ts";
import type { ItemEntry } from "./results.ts";
import type { TimeSeriesData } from "../primitives/timeseries/index.ts";

registerAnnotationChartComponents();

type AnnotationResult =
  | { key: string; kind: "ready"; prepared: PreparedAnnotations; truncated: boolean;
      incidentOverlay: TimeSeriesData["incidentOverlay"] }
  | { key: string; kind: "unavailable" };

export function createAnnotations(project: Accessor<string>, item: Accessor<ItemSpec>, entry: Accessor<ItemEntry | undefined>) {
  const request = createMemo(() => {
    const selected = item();
    const result = entry();
    if (selected.primitive !== "timeseries"
      || result?.status !== "ready" || result.data.kind !== "series" || !result.data.window || !result.data.rows.length) return null;
    const sources = ANNOTATION_SOURCES.filter((source) => selected.config.annotations?.includes(source));
    if (!sources.length) return null;
    const events = sources.some((source) => source !== "deploys")
      ? [...new Set(querySourceEventIds(result.request.query))].sort() : [];
    const { window } = result.data;
    const target = project();
    return { key: canonicalJson([target, window, sources, events]), target, window, sources, events };
  });
  const [result, setResult] = createSignal<AnnotationResult>();
  createEffect(() => request()?.key, (key) => {
    const selected = request();
    if (key === undefined || !selected) return;
    const controller = new AbortController();
    void fetchAnnotations(selected.target, selected.window, selected.sources, selected.events, controller.signal).then((response) => {
      if (controller.signal.aborted) return;
      const prepared = prepareAnnotations(response.annotations, {
        enabledSources: selected.sources, itemEventTypes: selected.events,
      });
      const incidents = prepared.visible.filter((annotation) => annotation.kind === "alerts");
      const fromMs = toDate(BigInt(selected.window.from_ns)).getTime();
      const untilMs = toDate(BigInt(selected.window.until_ns)).getTime();
      const incidentOverlay = incidents.length ? {
        fromMs, untilMs, ...buildAnnotationChartMarks({ visible: incidents }, untilMs, fromMs),
      } : undefined;
      setResult({ key, kind: "ready", prepared, truncated: response.truncated, incidentOverlay });
    }, () => {
      if (!controller.signal.aborted) setResult({ key, kind: "unavailable" });
    });
    return () => controller.abort();
  });
  return () => {
    const value = result();
    return value && value.key === request()?.key ? value : undefined;
  };
}
