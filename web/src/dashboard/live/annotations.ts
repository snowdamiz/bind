import { createEffect, createMemo, createSignal, type Accessor } from "solid-js";
import { fetchAnnotations } from "../../api/dashboard-annotations.ts";
import { canonicalJson, querySourceEventIds } from "../controls/query-ir.ts";
import { prepareAnnotations, type PreparedAnnotations } from "../inspect/annotations.ts";
import type { ItemSpec } from "../builder/spec.ts";
import type { ItemEntry } from "./results.ts";

type AnnotationResult =
  | { key: string; kind: "ready"; prepared: PreparedAnnotations; truncated: boolean }
  | { key: string; kind: "unavailable" };

export function createAnnotations(project: Accessor<string>, item: Accessor<ItemSpec>, entry: Accessor<ItemEntry | undefined>) {
  const request = createMemo(() => {
    const selected = item();
    const result = entry();
    if (selected.primitive !== "timeseries"
      || result?.status !== "ready" || result.data.kind !== "series" || !result.data.window || !result.data.rows.length) return null;
    const sources = (["deploys", "parser_changes"] as const).filter((source) => selected.config.annotations?.includes(source));
    if (!sources.length) return null;
    const events = sources.includes("parser_changes") ? [...new Set(querySourceEventIds(result.request.query))].sort() : [];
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
      const prepared = prepareAnnotations(response.annotations, { enabledSources: selected.sources,
        ...(selected.events.length ? { itemEventTypes: selected.events } : {}) });
      setResult({ key, kind: "ready", prepared, truncated: response.truncated });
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
